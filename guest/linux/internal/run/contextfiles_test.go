//go:build unix

package run

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// TestMain lets the test binary stand in for aviary-guest as the child of a
// context read: started with the argument ContextCommand it serves one request.
func TestMain(m *testing.M) {
	if len(os.Args) == 2 && os.Args[1] == ContextCommand {
		os.Exit(ServeContextRead(os.Stdin, os.Stdout))
	}
	// Configure writes /etc/gitconfig: no test may reach the real one.
	etc, err := os.MkdirTemp("", "aviary-etc")
	if err == nil {
		err = os.Chmod(etc, 0o755)
	}
	if err != nil {
		panic(err)
	}
	gitRoot, gitUID, gitGID = etc, os.Getuid(), os.Getgid()
	code := m.Run()
	_ = os.RemoveAll(etc)
	os.Exit(code)
}

func put(t *testing.T, path, data string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
}

func link(t *testing.T, target, path string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
}

func ask(base, path string, folder bool, op string, index int64) contextChildAnswer {
	return contextAnswerFor(contextChildRequest{Base: base, Path: path, Folder: folder, Op: op, Index: index})
}

func names(a contextChildAnswer) []string {
	var out []string
	for _, f := range a.Files {
		out = append(out, f.Name)
	}
	return out
}

func TestContextChildReadsAFileAndAFolder(t *testing.T) {
	base := t.TempDir()
	put(t, filepath.Join(base, "CLAUDE.md"), "hello")
	put(t, filepath.Join(base, "mem/b.md"), "bb")
	put(t, filepath.Join(base, "mem/a/x.md"), "x")
	put(t, filepath.Join(base, "mem/a.md"), "a")

	a := ask(base, "CLAUDE.md", false, contextOpList, 0)
	if a.Status != proto.ContextStatusOK || len(a.Files) != 1 || a.Files[0] != (contextChildFile{Name: "", Size: 5}) {
		t.Fatalf("file list %+v", a)
	}
	a = ask(base, "CLAUDE.md", false, contextOpRead, 0)
	if a.Status != proto.ContextStatusOK || string(a.Data) != "hello" || a.Size != 5 || a.Truncated {
		t.Fatalf("file read %+v", a)
	}
	a = ask(base, "mem", true, contextOpList, 0)
	if got := strings.Join(names(a), ","); a.Status != proto.ContextStatusOK || got != "a.md,a/x.md,b.md" {
		t.Fatalf("folder list %q %+v", got, a)
	}
	a = ask(base, "mem", true, contextOpRead, 1)
	if a.Status != proto.ContextStatusOK || string(a.Data) != "x" {
		t.Fatalf("folder read %+v", a)
	}
}

// Security: a link anywhere is refused, never followed.
func TestContextChildRefusesLinks(t *testing.T) {
	base := t.TempDir()
	secret := filepath.Join(t.TempDir(), "secret")
	put(t, secret, "root only")
	link(t, filepath.Dir(secret), filepath.Join(base, "mid"))
	link(t, secret, filepath.Join(base, "last.md"))
	link(t, filepath.Dir(secret), filepath.Join(base, "folderlink"))
	for _, c := range []struct {
		path   string
		folder bool
	}{{"mid/secret", false}, {"last.md", false}, {"folderlink", true}, {"mid", true}} {
		for _, op := range []string{contextOpList, contextOpRead} {
			a := ask(base, c.path, c.folder, op, 0)
			if a.Status != proto.ContextStatusRefused || len(a.Data) > 0 || len(a.Files) > 0 {
				t.Errorf("%s %s: %+v", c.path, op, a)
			}
		}
	}
	// A link inside a listed folder is skipped, a file or a folder.
	put(t, filepath.Join(base, "mem/real.md"), "r")
	link(t, secret, filepath.Join(base, "mem/a-link.md"))
	link(t, filepath.Dir(secret), filepath.Join(base, "mem/b-dir"))
	a := ask(base, "mem", true, contextOpList, 0)
	if got := strings.Join(names(a), ","); got != "real.md" {
		t.Errorf("listed %q", got)
	}
	if a := ask(base, "mem", true, contextOpRead, 1); a.Status != proto.ContextStatusNotFound {
		t.Errorf("index past the listing: %+v", a)
	}
	// The base itself a link.
	if a := ask(filepath.Join(base, "mid"), "secret", false, contextOpRead, 0); a.Status != proto.ContextStatusRefused {
		t.Errorf("base a link: %+v", a)
	}
}

// Security: a FIFO at the file path does not block the child, and a device or
// any other kind is not read.
func TestContextChildFIFODoesNotBlock(t *testing.T) {
	base := t.TempDir()
	if err := syscall.Mkfifo(filepath.Join(base, "pipe"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(filepath.Join(base, "mem-pipe"), 0o644); err != nil {
		t.Fatal(err)
	}
	done := make(chan contextChildAnswer, 2)
	go func() {
		done <- ask(base, "pipe", false, contextOpRead, 0)
		done <- ask(base, "pipe", false, contextOpList, 0)
	}()
	for range 2 {
		select {
		case a := <-done:
			if a.Status != proto.ContextStatusRefused {
				t.Errorf("FIFO: %+v", a)
			}
		case <-time.After(wait):
			t.Fatal("the child blocked on a FIFO")
		}
	}
	// A FIFO in a listed folder is skipped.
	if a := ask(filepath.Dir(base), filepath.Base(base), true, contextOpList, 0); len(a.Files) != 0 {
		t.Errorf("listed %v", names(a))
	}
	// A folder where a file is expected, and the other way round.
	put(t, filepath.Join(base, "d/f"), "")
	if a := ask(base, "d", false, contextOpRead, 0); a.Status != proto.ContextStatusRefused {
		t.Errorf("folder as a file: %+v", a)
	}
	if a := ask(base, "d/f", true, contextOpList, 0); a.Status != proto.ContextStatusRefused {
		t.Errorf("file as a folder: %+v", a)
	}
	if a := ask(base, "d/f/g", false, contextOpRead, 0); a.Status != proto.ContextStatusNotFound {
		t.Errorf("a file in the middle: %+v", a)
	}
	if a := ask(base, "absent/x", false, contextOpRead, 0); a.Status != proto.ContextStatusNotFound {
		t.Errorf("absent: %+v", a)
	}
}

func TestContextChildUnreadableIsRefused(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads everything")
	}
	base := t.TempDir()
	put(t, filepath.Join(base, "f"), "x")
	if err := os.Chmod(filepath.Join(base, "f"), 0); err != nil {
		t.Fatal(err)
	}
	if a := ask(base, "f", false, contextOpRead, 0); a.Status != proto.ContextStatusRefused {
		t.Errorf("unreadable: %+v", a)
	}
}

func TestContextChildReadsTheStartOfABigFile(t *testing.T) {
	base := t.TempDir()
	big := bytes.Repeat([]byte("z"), proto.ContextDataBytes+10)
	if err := os.WriteFile(filepath.Join(base, "big"), big, 0o644); err != nil {
		t.Fatal(err)
	}
	a := ask(base, "big", false, contextOpRead, 0)
	if a.Status != proto.ContextStatusOK || len(a.Data) != proto.ContextDataBytes ||
		a.Size != int64(len(big)) || !a.Truncated {
		t.Fatalf("status %s, %d bytes of %d, truncated %v", a.Status, len(a.Data), a.Size, a.Truncated)
	}
}

// A file that grows during the read: the data never exceeds the size of the
// fstat, and the answer always passes the protocol's check.
func TestContextChildFileThatGrows(t *testing.T) {
	base := t.TempDir()
	path := filepath.Join(base, "log")
	put(t, path, "start\n")
	stop := make(chan struct{})
	grown := make(chan struct{})
	go func() {
		defer close(grown)
		f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
		if err != nil {
			return
		}
		defer func() { _ = f.Close() }()
		line := bytes.Repeat([]byte("g"), 4096)
		for {
			select {
			case <-stop:
				return
			default:
				_, _ = f.Write(line)
			}
		}
	}()
	for range 50 {
		a := ask(base, "log", false, contextOpRead, 0)
		m := proto.ContextData{Request: 1, Status: a.Status, Size: a.Size, Data: a.Data, Truncated: a.Truncated}
		if m.Data == nil {
			m.Data = []byte{}
		}
		if err := m.Validate(); err != nil || a.Status != proto.ContextStatusOK {
			close(stop)
			<-grown
			t.Fatalf("%v: status %s, %d bytes of %d", err, a.Status, len(a.Data), a.Size)
		}
	}
	close(stop)
	<-grown
}

func TestContextChildListsMemoryFirstUnderTheCap(t *testing.T) {
	base := t.TempDir()
	for i := range 70 {
		put(t, filepath.Join(base, "projects", "p", fmt.Sprintf("a%02d.jsonl", i)), "")
	}
	put(t, filepath.Join(base, "projects", "p", "memory", "m.md"), "")
	a := ask(base, "projects", true, contextOpList, 0)
	if len(a.Files) != proto.ContextListFiles {
		t.Fatalf("%d files", len(a.Files))
	}
	if !slices.Contains(names(a), "p/memory/m.md") {
		t.Errorf("memory file dropped: %v", names(a))
	}
}

func TestContextChildListLimits(t *testing.T) {
	base := t.TempDir()
	for i := range 70 {
		put(t, filepath.Join(base, "many", fmt.Sprintf("f%02d", i)), "")
	}
	a := ask(base, "many", true, contextOpList, 0)
	if len(a.Files) != proto.ContextListFiles || a.Files[0].Name != "f00" || a.Files[63].Name != "f63" {
		t.Errorf("%d files: %v", len(a.Files), names(a))
	}
	if a := ask(base, "many", true, contextOpRead, proto.ContextIndexMax); a.Status != proto.ContextStatusOK {
		t.Errorf("index 63: %+v", a)
	}

	// Three levels are listed, the fourth is not.
	put(t, filepath.Join(base, "deep/1"), "")
	put(t, filepath.Join(base, "deep/a/2"), "")
	put(t, filepath.Join(base, "deep/a/b/3"), "")
	put(t, filepath.Join(base, "deep/a/b/c/4"), "")
	if got := strings.Join(names(ask(base, "deep", true, contextOpList, 0)), ","); got != "1,a/2,a/b/3" {
		t.Errorf("deep: %q", got)
	}

	// Names that are not clean or are too long are skipped.
	put(t, filepath.Join(base, "odd/ok"), "")
	put(t, filepath.Join(base, "odd/bad\x1bname"), "")
	long := filepath.Join(base, "odd", strings.Repeat("a", 255), strings.Repeat("b", 255), "cc") // 514 bytes
	put(t, long, "")
	if got := strings.Join(names(ask(base, "odd", true, contextOpList, 0)), ","); got != "ok" {
		t.Errorf("odd: %q", got)
	}

	// At most contextLookedAt folder entries are read: a folder full of
	// links uses them up, and the folder after it is not read.
	for i := range contextLookedAt {
		link(t, "x", filepath.Join(base, "wide/a", fmt.Sprintf("l%04d", i)))
	}
	put(t, filepath.Join(base, "wide/z/late"), "")
	if a := ask(base, "wide", true, contextOpList, 0); a.Status != proto.ContextStatusOK || len(a.Files) != 0 {
		t.Errorf("wide: %v", names(a))
	}
}

func TestServeContextReadRefusesABadRequest(t *testing.T) {
	base := t.TempDir()
	for _, in := range []string{
		`not json`,
		`{"base":"` + base + `","path":"x","folder":false,"op":"list","index":0,"more":1}`,
		`{"base":"relative","path":"x","folder":false,"op":"list","index":0}`,
		`{"base":"` + base + `","path":"/x","folder":false,"op":"list","index":0}`,
		`{"base":"` + base + `","path":"a/../x","folder":false,"op":"list","index":0}`,
		`{"base":"` + base + `","path":"x","folder":false,"op":"write","index":0}`,
		`{"base":"` + base + `","path":"x","folder":false,"op":"list","index":0} {}`,
	} {
		var out bytes.Buffer
		if code := ServeContextRead(strings.NewReader(in), &out); code != 2 || out.Len() != 0 {
			t.Errorf("%s: exit %d, %q", in, code, out.String())
		}
	}
}

// The parent: the runner starts the child with the agent's identity and
// checks its answer.

func contextEnv(t *testing.T, program string, limit time.Duration) *env {
	t.Helper()
	return newEnv(t, func(c *Config) {
		c.ContextProgram = program
		c.ContextWait = limit
	})
}

func (e *env) configureContext() {
	e.configure(func(m *proto.ConfigureRun) {
		m.ContextFiles = []proto.ContextFile{
			{ID: "claude-md", Base: proto.ContextBaseWorkspace, Path: "CLAUDE.md"},
			{ID: "memory", Base: proto.ContextBaseHome, Path: ".claude/memory", Folder: true},
		}
	}, "/bin/true")
}

func contextAsk(t *testing.T, r *Runner, m proto.HostControl) proto.GuestControl {
	t.Helper()
	got := make(chan proto.GuestControl, 1)
	r.Context(m, func(a proto.GuestControl) { got <- a })
	select {
	case a := <-got:
		return a
	case <-time.After(wait):
		t.Fatal("no answer")
	}
	return nil
}

func testBinary(t *testing.T) string {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return exe
}

func TestRunnerContextRead(t *testing.T) {
	e := contextEnv(t, testBinary(t), 0)
	// Before configureRun: notFound.
	if a := contextAsk(t, e.r, proto.ContextList{Request: 1, Entry: "claude-md"}); a.(proto.ContextListed).Status != proto.ContextStatusNotFound {
		t.Errorf("before configure: %+v", a)
	}
	e.configureContext()
	put(t, filepath.Join(e.root, "CLAUDE.md"), "rules")
	put(t, filepath.Join(e.home, ".claude/memory/one.md"), "1")
	put(t, filepath.Join(e.home, ".claude/memory/two.md"), "22")

	a := contextAsk(t, e.r, proto.ContextList{Request: 2, Entry: "memory"})
	want := proto.ContextListed{Request: 2, Status: proto.ContextStatusOK,
		Files: []proto.ContextListedFile{{Name: "one.md", Size: 1}, {Name: "two.md", Size: 2}}}
	if fmt.Sprint(a) != fmt.Sprint(want) {
		t.Errorf("list: %+v", a)
	}
	a = contextAsk(t, e.r, proto.ContextRead{Request: 3, Entry: "claude-md", Index: 0})
	if d, ok := a.(proto.ContextData); !ok || d.Request != 3 || string(d.Data) != "rules" || d.Size != 5 {
		t.Errorf("read: %+v", a)
	}
	// The child got the agent's identity, an empty environment and only the
	// command's argument.
	spec := e.spawn.last()
	if spec.Cred == nil || spec.Cred.UID != uint32(os.Getuid()) || spec.Cred.GID != uint32(os.Getgid()) ||
		len(spec.Env) != 0 || strings.Join(spec.Argv[1:], " ") != ContextCommand {
		t.Errorf("spec %+v", spec)
	}
	// An unknown entry: notFound, and no child.
	before := len(e.spawn.specs)
	if a := contextAsk(t, e.r, proto.ContextRead{Request: 4, Entry: "other"}); a.(proto.ContextData).Status != proto.ContextStatusNotFound {
		t.Errorf("unknown: %+v", a)
	}
	if len(e.spawn.specs) != before {
		t.Error("a child ran for an unknown entry")
	}
}

func script(t *testing.T, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "child")
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

// Security: whatever the child does, the answer is failed and checked.
func TestRunnerContextBadChildren(t *testing.T) {
	for name, body := range map[string]string{
		"too much":       "head -c 600000 /dev/zero | tr '\\0' 'a'",
		"wrong JSON":     `printf '{"status":"ok","files":[],"extra":1}'`,
		"two objects":    `printf '{"status":"notFound"}{"status":"ok"}'`,
		"not JSON":       `printf 'hello'`,
		"bad name":       `printf '{"status":"ok","files":[{"name":"../x","size":1}]}'`,
		"nameless":       `printf '{"status":"ok","files":[{"name":"","size":1}]}'`,
		"bad status":     `printf '{"status":"great"}'`,
		"data in a list": `printf '{"status":"ok","files":[{"name":"a","size":1}],"data":"eA=="}'`,
		"non-zero exit":  `printf '{"status":"notFound"}'; exit 3`,
		"hangs":          `exec sleep 30`,
	} {
		t.Run(name, func(t *testing.T) {
			e := contextEnv(t, script(t, body), 300*time.Millisecond)
			e.configureContext()
			a := contextAsk(t, e.r, proto.ContextList{Request: 7, Entry: "memory"})
			if l, ok := a.(proto.ContextListed); !ok || l.Status != proto.ContextStatusFailed || l.Request != 7 || len(l.Files) != 0 {
				t.Errorf("got %+v", a)
			}
		})
	}
	// A read whose data is longer than its size, or truncated wrongly.
	for name, body := range map[string]string{
		"data over size": `printf '{"status":"ok","size":1,"data":"eHg="}'`,
		"truncated lie":  `printf '{"status":"ok","size":2,"data":"eHg=","truncated":true}'`,
		"files in read":  `printf '{"status":"ok","files":[{"name":"a","size":1}]}'`,
	} {
		t.Run(name, func(t *testing.T) {
			e := contextEnv(t, script(t, body), 0)
			e.configureContext()
			a := contextAsk(t, e.r, proto.ContextRead{Request: 8, Entry: "claude-md"})
			if d, ok := a.(proto.ContextData); !ok || d.Status != proto.ContextStatusFailed || len(d.Data) != 0 {
				t.Errorf("got %+v", a)
			}
		})
	}
}

// One read at a time: a second request while one runs answers failed, and
// the first still answers.
func TestRunnerContextOneAtATime(t *testing.T) {
	e := contextEnv(t, script(t, `exec sleep 30`), 2*time.Second)
	e.configureContext()
	first := make(chan proto.GuestControl, 1)
	e.r.Context(proto.ContextList{Request: 1, Entry: "memory"}, func(a proto.GuestControl) { first <- a })
	second := contextAsk(t, e.r, proto.ContextRead{Request: 2, Entry: "claude-md"})
	if d, ok := second.(proto.ContextData); !ok || d.Status != proto.ContextStatusFailed || d.Request != 2 {
		t.Errorf("second: %+v", second)
	}
	select {
	case a := <-first:
		if l, ok := a.(proto.ContextListed); !ok || l.Status != proto.ContextStatusFailed || l.Request != 1 {
			t.Errorf("first: %+v", a)
		}
	case <-time.After(wait):
		t.Fatal("the first read never answered")
	}
	// The slot is free again.
	e.r.cfg.ContextProgram = testBinary(t)
	if a := contextAsk(t, e.r, proto.ContextList{Request: 3, Entry: "memory"}); a.(proto.ContextListed).Status != proto.ContextStatusNotFound {
		t.Errorf("third: %+v", a)
	}
}

// refusingSpawner records what it is asked to start and starts nothing.
type refusingSpawner struct{ specs []Spec }

func (s *refusingSpawner) Start(spec Spec) (Process, error) {
	s.specs = append(s.specs, spec)
	return nil, fmt.Errorf("not started")
}

// Security: the child gets the agent's supplementary groups and no other,
// works in / and has no standard error; with ContextProgram empty it is this
// binary.
func TestContextChildSpec(t *testing.T) {
	sp := &refusingSpawner{}
	e := newEnv(t, func(c *Config) { c.Spawner = sp })
	e.configureContext()
	group := "dev:x:4242:other,agent\nnope:x:5151:other\n"
	if err := os.WriteFile(e.r.cfg.GroupFile, []byte(group), 0o644); err != nil {
		t.Fatal(err)
	}
	a := contextAsk(t, e.r, proto.ContextList{Request: 1, Entry: "memory"})
	if l, ok := a.(proto.ContextListed); !ok || l.Status != proto.ContextStatusFailed {
		t.Errorf("answer %+v", a)
	}
	if len(sp.specs) != 1 {
		t.Fatalf("%d starts", len(sp.specs))
	}
	spec := sp.specs[0]
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if spec.Path != exe {
		t.Errorf("program %q, want this binary %q", spec.Path, exe)
	}
	if spec.Dir != "/" {
		t.Errorf("folder %q", spec.Dir)
	}
	if spec.Stderr != nil {
		t.Error("the child has a standard error")
	}
	want := fmt.Sprint([]uint32{uint32(os.Getgid()), 4242})
	if spec.Cred == nil || fmt.Sprint(spec.Cred.Groups) != want {
		t.Errorf("credential %+v, want groups %s", spec.Cred, want)
	}
}

// Security: once the child was reaped its pid is not signalled; before, its
// group gets SIGKILL.
func TestKillUnlessReaped(t *testing.T) {
	var calls [][2]int
	kill := func(pgid int, sig syscall.Signal) error {
		calls = append(calls, [2]int{pgid, int(sig)})
		return nil
	}
	killUnlessReaped(true, kill, 4321)
	if len(calls) != 0 {
		t.Errorf("a reaped child was signalled: %v", calls)
	}
	killUnlessReaped(false, kill, 4321)
	if len(calls) != 1 || calls[0] != [2]int{4321, int(syscall.SIGKILL)} {
		t.Errorf("calls %v", calls)
	}
}

// A child that writes too much and exits at once: the answer is failed, and
// a signal, if one was sent before the exit was taken, goes to the child's
// group only.
func TestRunnerContextTooMuchAndExit(t *testing.T) {
	e := contextEnv(t, script(t, "head -c 600000 /dev/zero; exit 0"), 0)
	e.configureContext()
	a := contextAsk(t, e.r, proto.ContextList{Request: 9, Entry: "memory"})
	if l, ok := a.(proto.ContextListed); !ok || l.Status != proto.ContextStatusFailed {
		t.Errorf("got %+v", a)
	}
	pid := 0
	for _, c := range e.kills.list() {
		if pid == 0 {
			pid = c[0]
		}
		if c[0] != pid || c[1] != int(syscall.SIGKILL) {
			t.Errorf("signals %v", e.kills.list())
		}
	}
}

// Security: a size over the protocol's largest integer is reported as that
// integer, so one sparse file does not fail the listing.
func TestWireSizeIsClamped(t *testing.T) {
	for in, want := range map[int64]int64{
		0: 0, 5: 5, -1: 0,
		proto.MaxSafeInteger:     proto.MaxSafeInteger,
		proto.MaxSafeInteger + 1: proto.MaxSafeInteger,
		1 << 62:                  proto.MaxSafeInteger,
	} {
		if got := wireSize(in); got != want {
			t.Errorf("wireSize(%d) = %d, want %d", in, got, want)
		}
	}
	// The clamped size passes the protocol check.
	l := proto.ContextListed{Request: 1, Status: proto.ContextStatusOK,
		Files: []proto.ContextListedFile{{Name: "big", Size: wireSize(1 << 60)}}}
	if err := l.Validate(); err != nil {
		t.Error(err)
	}
}
