package sift

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"reflect"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/siftreport"
)

// The `wrap` attachment (Codex): the hook `sift-rewrite` turns a command a rule
// matches into `/usr/local/bin/aviary-sift run -- <the command>` (rewrite.go), and `aviary-sift
// run` starts the command, collects its output, runs the engine and prints the result.

const (
	// RunPath is the absolute path of aviary-sift in a run's VM. The rewrite names it whole, so no
	// PATH entry and no file of the project can stand in for it.
	RunPath = "/usr/local/bin/aviary-sift"
	// RewriteBytes bounds the command text the hook rewrites.
	RewriteBytes = 8 << 10
	// RunCollectBytes is what `run` collects of stdout and stderr together. Beyond it, what was
	// collected goes out raw and the rest streams through.
	RunCollectBytes = 16 << 20
	// runWaitDelay is how long `run` waits for the output pipes after the program ended, when a
	// background child keeps them open; then it prints the result.
	runWaitDelay = time.Second
	// runLateLimit is how long late output of such a child is then passed on raw.
	runLateLimit = 10 * time.Second
	// runSpoolAfter is when a command still running gets a spool file and one line that names it.
	runSpoolAfter = 10 * time.Second
)

// Exit codes of `run` itself, as a shell gives them.
const (
	RunNotFound      = 127
	RunCannotExecute = 126
	RunUsage         = 2
)

// RunOptions are the parts of `aviary-sift run` that tests replace.
type RunOptions struct {
	Dir    string // the store; "" means no store and no spool
	Stdin  io.Reader
	Stdout io.Writer
	Stderr io.Writer
	// Terminal tells whether a file is a terminal. Nil means the real check.
	Terminal func(f *os.File) bool
	// Engine runs the engine; nil means Sift. Tests make it fail.
	Engine func(Input, Level) Result
	// Collect is the collect limit; zero means RunCollectBytes.
	Collect int
	// After is the clock of the waits for the pipes after the program ended (time.After when
	// nil); SpoolAfter fires when the spool starts (runSpoolAfter when nil).
	After      func(time.Duration) <-chan time.Time
	SpoolAfter func() <-chan time.Time
}

const runUsageText = "usage: aviary-sift run [--level smart|cap] -- program [args...]"

// Run is `aviary-sift run [--level smart|cap] -- program args...`. It runs the program with no
// shell of its own, by a PATH lookup as the shell does (a file that is not a binary runs with
// /bin/sh, as the shell does), in the same folder, with the same environment, standard input and
// process group, and exits with the program's status (128+n for a signal n).
//
// When standard input or standard output is a terminal, the program runs with the terminal as it
// is and nothing is sifted. Otherwise stdout and stderr are collected (one text, in order, when
// they are the same file), up to the collect limit, and the engine's text is printed only at level
// smart when a rule shortened the output and the store kept it whole; in every other case the
// output goes out raw. A command still running after runSpoolAfter gets a spool file in the store
// with the output so far, named in one line on stderr, so an agent whose command was killed can
// read it; the spool is removed at the end.
func Run(args []string, o RunOptions) int {
	level := Smart
	for len(args) > 0 && args[0] != "--" {
		if len(args) >= 2 && args[0] == "--level" && (args[1] == "smart" || args[1] == "cap") {
			if args[1] == "cap" {
				level = Cap
			}
			args = args[2:]
			continue
		}
		_, _ = fmt.Fprintln(o.Stderr, runUsageText)
		return RunUsage
	}
	if len(args) < 2 {
		_, _ = fmt.Fprintln(o.Stderr, runUsageText)
		return RunUsage
	}
	argv := args[1:]
	after := o.After
	if after == nil {
		after = time.After
	}
	// Signals are caught before the program starts: one that comes in between waits in the
	// channel and is handled once the program runs.
	sigs := make(chan os.Signal, 8)
	signal.Notify(sigs, caught...)
	defer signal.Stop(sigs)
	if beforeStart != nil {
		beforeStart()
	}
	terminal := o.Terminal
	if terminal == nil {
		terminal = isTerminal
	}
	if isTerm(o.Stdin, terminal) || isTerm(o.Stdout, terminal) {
		cmd, code := start(argv, o.Stdin, o.Stdout, o.Stderr, o.Stderr)
		if cmd == nil {
			return code
		}
		return wait(cmd, sigs, after)
	}
	limit := o.Collect
	if limit <= 0 {
		limit = RunCollectBytes
	}
	c := &collector{limit: limit, out: o.Stdout, errOut: o.Stderr, combined: sameFile(o.Stdout, o.Stderr)}
	outR, outW, err := os.Pipe()
	if err != nil {
		_, _ = fmt.Fprintf(o.Stderr, "aviary-sift: %v\n", err)
		return RunCannotExecute
	}
	errR, errW := outR, outW
	if !c.combined {
		if errR, errW, err = os.Pipe(); err != nil {
			_ = outR.Close()
			_ = outW.Close()
			_, _ = fmt.Fprintf(o.Stderr, "aviary-sift: %v\n", err)
			return RunCannotExecute
		}
	}
	cmd, code := start(argv, o.Stdin, outW, errW, o.Stderr)
	_ = outW.Close()
	if errW != outW {
		_ = errW.Close()
	}
	var readers sync.WaitGroup
	read := func(r *os.File, stream int) {
		defer readers.Done()
		defer func() { _ = r.Close() }()
		buf := make([]byte, 64<<10)
		for {
			n, err := r.Read(buf)
			if n > 0 {
				c.write(stream, buf[:n])
			}
			if err != nil {
				return
			}
		}
	}
	readers.Add(1)
	go read(outR, 0)
	if errR != outR {
		readers.Add(1)
		go read(errR, 1)
	}
	if cmd == nil {
		readers.Wait()
		return code
	}
	drained := make(chan struct{})
	go func() { readers.Wait(); close(drained) }()
	ended := make(chan struct{})
	spoolAfter := o.SpoolAfter
	if spoolAfter == nil {
		spoolAfter = func() <-chan time.Time { return time.After(runSpoolAfter) }
	}
	if o.Dir != "" {
		go func() {
			select {
			case <-spoolAfter():
				c.startSpool(NewStore(o.Dir))
			case <-ended:
			}
		}()
	}
	status := wait(cmd, sigs, after)
	select {
	case <-drained:
	case <-after(runWaitDelay):
	}
	c.finish(func(stdout, stderr string) (string, string, bool) {
		return sifted(argv, stdout, stderr, status, level, o)
	})
	// A background child may still write: its output goes on raw, for a bounded time.
	select {
	case <-drained:
	case <-after(runLateLimit):
	}
	close(ended)
	c.endSpool()
	return status
}

// sifted runs the engine and gives its text, or false for the raw output.
func sifted(argv []string, stdout, stderr string, status int, level Level, o RunOptions) (out, errOut string, ok bool) {
	defer func() {
		if recover() != nil {
			out, errOut, ok = "", "", false
		}
	}()
	if level != Smart {
		return "", "", false
	}
	engine := o.Engine
	if engine == nil {
		engine = Sift
	}
	res := engine(Input{Command: quoteArgs(argv), Stdout: stdout, Stderr: stderr, Exit: &status}, Smart)
	if res.Rule == "" || !res.Changed {
		return "", "", false
	}
	out, errOut = res.Stdout, res.Stderr
	if res.Lost {
		// The recall line ends stdout; Codex shows the two texts in one.
		full := stdout
		if stderr != "" {
			if full != "" && !strings.HasSuffix(full, "\n") {
				full += "\n"
			}
			full += stderr
		}
		if o.Dir == "" {
			return "", "", false
		}
		s := NewStore(o.Dir)
		if len(full) > s.Limit() {
			return "", "", false
		}
		id, cut, err := s.Put(full)
		if err != nil || cut {
			return "", "", false
		}
		if out != "" && !strings.HasSuffix(out, "\n") {
			out += "\n"
		}
		out += RecallLine(res.LinesLeftOut, id) + "\n"
	}
	siftreport.Send(siftreport.Socket, siftreport.Report{Rule: siftreport.RuleOf(res.Rule, false),
		BytesIn: int64(len(stdout) + len(stderr)), BytesOut: int64(len(out) + len(errOut)), LinesLeftOut: int64(res.LinesLeftOut)})
	return out, errOut, true
}

// quoteArgs writes argv as a command text for the engine's parser.
func quoteArgs(argv []string) string {
	q := make([]string, len(argv))
	for i, a := range argv {
		if a != "" && strings.IndexFunc(a, func(r rune) bool {
			safe := r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("-_./=:,+@%", r)
			return !safe
		}) < 0 {
			q[i] = a
			continue
		}
		q[i] = "'" + strings.ReplaceAll(a, "'", `'\''`) + "'"
	}
	return strings.Join(q, " ")
}

// command looks the program up as the shell does: a name with a slash is a path, any other name
// is looked up in PATH. A name not found gives the shell's 127 and message.
func command(argv []string, stderr io.Writer) (*exec.Cmd, int) {
	name := argv[0]
	file := name
	if !strings.Contains(name, "/") {
		found, err := exec.LookPath(name)
		// A PATH entry that is relative (".") is the person's own PATH: the shell would run it.
		if err != nil && !errors.Is(err, exec.ErrDot) {
			_, _ = fmt.Fprintf(stderr, "aviary-sift: %s: command not found\n", name)
			return nil, RunNotFound
		}
		file = found
	} else if st, err := os.Stat(name); err != nil {
		_, _ = fmt.Fprintf(stderr, "aviary-sift: %s: No such file or directory\n", name)
		return nil, RunNotFound
	} else if st.IsDir() || st.Mode().Perm()&0o111 == 0 {
		_, _ = fmt.Fprintf(stderr, "aviary-sift: %s: Permission denied\n", name)
		return nil, RunCannotExecute
	}
	cmd := &exec.Cmd{Path: file, Args: argv}
	return cmd, 0
}

// start starts the program with the given standard files. A file that the kernel does not run
// (ENOEXEC) runs with /bin/sh, as the shell does.
func start(argv []string, stdin io.Reader, stdout, stderr io.Writer, msg io.Writer) (*exec.Cmd, int) {
	cmd, code := command(argv, msg)
	if cmd == nil {
		return nil, code
	}
	prepare := func(cmd *exec.Cmd) {
		cmd.Stdin, cmd.Stdout, cmd.Stderr = stdin, stdout, stderr
		cmd.SysProcAttr = procAttr()
	}
	prepare(cmd)
	err := cmd.Start()
	if errors.Is(err, syscall.ENOEXEC) {
		cmd = &exec.Cmd{Path: "/bin/sh", Args: append([]string{"sh", cmd.Path}, argv[1:]...)}
		prepare(cmd)
		err = cmd.Start()
	}
	if err != nil {
		code := RunCannotExecute
		if errors.Is(err, os.ErrNotExist) {
			code = RunNotFound
		}
		_, _ = fmt.Fprintf(msg, "aviary-sift: %s: %v\n", argv[0], err)
		return nil, code
	}
	return cmd, 0
}

// beforeStart is called between catching the signals and starting the program. Tests set it.
var beforeStart func()

// passOnDelay is how long run waits before it passes a TERM or HUP on: a signal to the process
// group has reached the program already, and a program that ended by it needs nothing more.
const passOnDelay = time.Second

// passedOn are the signals `run` passes to the program. The program shares run's process group,
// so a signal to the group (a terminal's INT or QUIT, a kill of the group) reaches it directly;
// TERM and HUP may be sent to run alone, and are passed on when the program still lives
// passOnDelay later. A program that outlives a TERM to the group may still see it twice.
var passedOn = []os.Signal{syscall.SIGTERM, syscall.SIGHUP}

// caught are the signals run outlives, to print what it has and exit with the program's status.
var caught = []os.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT}

// wait waits for the started program, passing on TERM and HUP (see passedOn), and returns its
// status.
func wait(cmd *exec.Cmd, sigs <-chan os.Signal, after func(time.Duration) <-chan time.Time) int {
	done := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			select {
			case <-done:
				return
			case s := <-sigs:
				for _, p := range passedOn {
					if s != p {
						continue
					}
					wg.Add(1)
					go func() {
						defer wg.Done()
						select {
						case <-done:
						case <-after(passOnDelay):
							_ = cmd.Process.Signal(s)
						}
					}()
				}
			}
		}
	}()
	_ = cmd.Wait()
	close(done)
	wg.Wait()
	return exitStatus(cmd.ProcessState)
}

// exitStatus is the shell's status of a finished process: its code, or 128+n for signal n.
func exitStatus(ps *os.ProcessState) int {
	if ps == nil {
		return RunCannotExecute
	}
	if ws, ok := ps.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return 128 + int(ws.Signal())
	}
	return ps.ExitCode()
}

func isTerm(v any, terminal func(*os.File) bool) bool {
	f, ok := v.(*os.File)
	return ok && f != nil && terminal(f)
}

// sameFile tells whether two writers are one place (2>&1): the same value, or two files of the
// same open file.
func sameFile(a, b io.Writer) bool {
	fa, okA := a.(*os.File)
	fb, okB := b.(*os.File)
	if okA && okB {
		if fa == fb {
			return true
		}
		sa, errA := fa.Stat()
		sb, errB := fb.Stat()
		return errA == nil && errB == nil && os.SameFile(sa, sb)
	}
	va, vb := reflect.ValueOf(a), reflect.ValueOf(b)
	return va.IsValid() && vb.IsValid() && va.Kind() == reflect.Pointer && vb.Kind() == reflect.Pointer &&
		va.Type() == vb.Type() && va.Pointer() == vb.Pointer()
}

// collector keeps stdout and stderr up to limit bytes together (one text when combined). Past the
// limit, or once the result was printed, it writes what comes raw.
type collector struct {
	mu          sync.Mutex
	limit       int
	total       int
	over        bool // the collected text went out; what comes now goes out raw
	combined    bool
	buf         [2][]byte
	out, errOut io.Writer
	spool       *os.File
	spoolStore  *Store
	spoolName   string
}

func (c *collector) dest(stream int) io.Writer {
	if stream == 1 && !c.combined {
		return c.errOut
	}
	return c.out
}

func (c *collector) write(stream int, p []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.combined {
		stream = 0
	}
	if !c.over && c.total+len(p) <= c.limit {
		c.buf[stream] = append(c.buf[stream], p...)
		c.total += len(p)
		if c.spool != nil {
			_, _ = c.spool.Write(p)
		}
		return
	}
	if !c.over {
		c.over = true
		_, _ = c.out.Write(c.buf[0])
		_, _ = c.dest(1).Write(c.buf[1])
		c.buf = [2][]byte{}
	}
	_, _ = c.dest(stream).Write(p)
}

// finish prints the result once: the engine's text when sift gives one, else the raw text.
func (c *collector) finish(sift func(stdout, stderr string) (string, string, bool)) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.over {
		return
	}
	c.over = true
	stdout, stderr := string(c.buf[0]), string(c.buf[1])
	c.buf = [2][]byte{}
	text, errText, ok := sift(stdout, stderr)
	if !ok {
		text, errText = stdout, stderr
	}
	_, _ = io.WriteString(c.out, text)
	_, _ = io.WriteString(c.dest(1), errText)
}

// startSpool makes the spool file, writes the output so far into it and names it on stderr.
func (c *collector) startSpool(s *Store) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.over || c.spool != nil {
		return
	}
	f, name, err := s.Spool()
	if err != nil {
		return
	}
	c.spool, c.spoolStore, c.spoolName = f, s, name
	_, _ = f.Write(c.buf[0])
	_, _ = f.Write(c.buf[1])
	_, _ = fmt.Fprintf(c.errOut, "[aviary-sift: the command still runs; its output is collected and printed at its end. The output so far: %s]\n", s.Dir+"/"+name)
}

// endSpool closes and removes the spool file.
func (c *collector) endSpool() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.spool == nil {
		return
	}
	_ = c.spool.Close()
	c.spoolStore.RemoveSpool(c.spoolName)
	c.spool = nil
}
