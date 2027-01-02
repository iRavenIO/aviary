//go:build linux

package pod

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/provision"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
	"golang.org/x/sys/unix"
)

// machine is a real pod.
type machine struct {
	keeper netip.AddrPort
	root   rootRun

	filesMu sync.Mutex
	files   map[int]bool // the processes that Start made for files
}

// asRoot is set once the run's program is root: signals go out as root then.
var asRoot atomic.Bool

const (
	probeTime   = 2 * time.Second
	commandTime = 30 * time.Second
	tunPath     = "/dev/net/tun"
)

func (m *machine) CanaryClosed(ctx context.Context, address string) bool {
	return link.CanaryClosed(ctx, address)
}

func (m *machine) Probe(ctx context.Context, addresses []string) []string {
	ctx, cancel := context.WithTimeout(ctx, probeTime)
	defer cancel()
	var mu sync.Mutex
	var wg sync.WaitGroup
	reached := []string{}
	for _, a := range addresses {
		wg.Go(func() {
			// A refusal is no answer of the address: some network plugins refuse in its place.
			c, err := new(net.Dialer).DialContext(ctx, "tcp", a)
			if err != nil {
				return
			}
			_ = c.Close()
			mu.Lock()
			defer mu.Unlock()
			reached = append(reached, a)
		})
	}
	wg.Wait()
	return reached
}

func (m *machine) Build(ctx context.Context, c link.Configure) (Device, error) {
	if err := closeFolders("/"); err != nil {
		return nil, err
	}
	ca := &provision.CA{Root: "/", Runner: provision.Command{}}
	if err := ca.Install(ctx, c.CertificateAuthority); err != nil {
		return nil, fmt.Errorf("the certificate authority: %w", err)
	}
	if err := setResolver("/etc/resolv.conf"); err != nil {
		return nil, err
	}
	dev, err := openTap()
	if err != nil {
		return nil, fmt.Errorf("the network device: %w", err)
	}
	if err := errors.Join(buildNetwork(ctx, runCommand, m.keeper, c.MAC), dev.Carrier(false)); err != nil {
		_ = dev.file.Close()
		return nil, err
	}
	return dev, nil
}

// Drops reads the filter's counter with the image's nft. In a run as root it is not read: root can replace that
// tool, and nothing of the image is started with the guest's rights once its program is root.
func (m *machine) Drops(ctx context.Context) (uint64, error) {
	return m.root.count(func() (uint64, error) { return dropped(ctx, runCommand) })
}

// runCommand runs a program of the image as root, with an environment of its own.
func runCommand(ctx context.Context, stdin, name string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, commandTime)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C"}
	cmd.Stdin = strings.NewReader(stdin)
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if err := cmd.Run(); err != nil {
		text := strings.TrimSpace(errOut.String())
		return "", fmt.Errorf("%s: %w: %.200s", name, err, text)
	}
	return out.String(), nil
}

// tap is the program's network device. Only this descriptor leads to it.
type tap struct{ file *os.File }

func (t *tap) Read(p []byte) (int, error) { return t.file.Read(p) }

func (t *tap) Write(p []byte) (int, error) { return t.file.Write(p) }

func (t *tap) Carrier(on bool) error {
	v := 0
	if on {
		v = 1
	}
	rc, err := t.file.SyscallConn()
	if err != nil {
		return err
	}
	var inner error
	if err := rc.Control(func(fd uintptr) { inner = unix.IoctlSetPointerInt(int(fd), unix.TUNSETCARRIER, v) }); err != nil {
		return err
	}
	return inner
}

// openTap makes the device, which belongs to root. The way to make another is taken away again: a test
// saw a program delete the device through a node that everybody could open.
func openTap() (*tap, error) {
	if err := os.MkdirAll("/dev/net", 0o755); err != nil {
		return nil, err
	}
	if err := os.Remove(tunPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	if err := unix.Mknod(tunPath, unix.S_IFCHR|0o600, int(unix.Mkdev(10, 200))); err != nil {
		return nil, fmt.Errorf("make %s: %w", tunPath, err)
	}
	fd, err := unix.Open(tunPath, unix.O_RDWR|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err := errors.Join(err, os.Remove(tunPath)); err != nil {
		// "Not permitted" here comes from the device rules of the container's runtime, not from a missing right.
		return nil, fmt.Errorf("open %s: %w", tunPath, err)
	}
	req, err := unix.NewIfreq(deviceName)
	if err == nil {
		req.SetUint16(unix.IFF_TAP | unix.IFF_NO_PI | unix.IFF_TUN_EXCL)
		err = unix.IoctlIfreq(fd, unix.TUNSETIFF, req)
	}
	if err == nil {
		err = unix.IoctlSetInt(fd, unix.TUNSETOWNER, 0)
	}
	if err != nil {
		_ = unix.Close(fd)
		return nil, err
	}
	return &tap{file: os.NewFile(uintptr(fd), deviceName)}, nil
}

// errThread says that a thread could not take its rights back. It is never used again then.
var errThread = errors.New("a thread lost its rights")

// asProgram runs f on a thread whose files belong to the program's user, so that what f makes is the
// program's. Without this the program could not open /dev/stdout again or its own terminal, and this pod
// has no right to give a file away.
func asProgram(f func() error) error {
	runtime.LockOSThread()
	fsuid := func(uid, gid int) bool {
		_ = unix.Setfsgid(gid)
		_ = unix.Setfsuid(uid)
		// The answer is the value before the call, so a second call that changes nothing gives the truth.
		u, _ := unix.SetfsuidRetUid(-1)
		g, _ := unix.SetfsgidRetGid(-1)
		return u == uid && g == gid
	}
	var err error
	if fsuid(programUID, programGID) {
		err = f()
	} else {
		err = errors.New("the program's user cannot be used")
	}
	if !fsuid(0, 0) {
		return errThread // the thread stays locked and dies with its goroutine
	}
	runtime.UnlockOSThread()
	return err
}

// signalAs sends a signal with the program's user as the effective user of one thread. This pod has no right
// to signal another user. The real and the saved user of the thread stay 0, so the program cannot
// signal it, and it can take its rights back.
func signalAs(pid int, sig syscall.Signal) error {
	return signalHow(asRoot.Load(), pid, sig, syscall.Kill, signalAsProgramUser)
}

func signalAsProgramUser(pid int, sig syscall.Signal) error {
	done := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		const keep = ^uintptr(0)
		if _, _, e := unix.RawSyscall(unix.SYS_SETRESUID, keep, programUID, keep); e != 0 {
			done <- e
			return // locked: the thread dies
		}
		_, _, sent := unix.RawSyscall(unix.SYS_KILL, uintptr(pid), uintptr(sig), 0)
		if _, _, e := unix.RawSyscall(unix.SYS_SETRESUID, keep, 0, keep); e != 0 {
			done <- errThread
			return
		}
		runtime.UnlockOSThread()
		if sent != 0 {
			done <- sent
			return
		}
		done <- nil
	}()
	return <-done
}

// SignalAll reaches every process of the pod but this one and process 1. All others are the program's, or a
// short command of this program, which nobody misses once the run ends.
func (m *machine) SignalAll(sig syscall.Signal) error { return signalAs(-1, sig) }

// process is a program that Launch became.
type process struct {
	cmd     *exec.Cmd
	in      io.WriteCloser
	out     *os.File
	err     *os.File
	console *os.File // the terminal, or nil

	mu   sync.Mutex
	over bool // its number may be another's now

	ended func() // nil, or what follows its end
}

func (p *process) Input() io.WriteCloser { return p.in }

func (p *process) Outputs() (Output, Output) {
	if p.err == nil {
		return p.out, nil
	}
	return p.out, p.err
}

func (p *process) Signal(sig syscall.Signal) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.over {
		return nil
	}
	return signalAs(-p.cmd.Process.Pid, sig)
}

func (p *process) Resize(s link.Size) error {
	if p.console == nil {
		return nil
	}
	return setSize(p.console, s)
}

func (p *process) Wait() (status, signal int) {
	// First only look, so that the number stays taken while Signal may use it.
	for {
		err := unix.Waitid(unix.P_PID, p.cmd.Process.Pid, nil, unix.WEXITED|unix.WNOWAIT, nil)
		if !errors.Is(err, unix.EINTR) {
			break
		}
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.over = true
	if p.ended != nil {
		p.ended()
	}
	_ = p.cmd.Wait()
	if ws, ok := p.cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return 0, int(ws.Signal())
	}
	return max(p.cmd.ProcessState.ExitCode(), 0), 0
}

// terminalInput keeps a terminal open when its input ends: the output is on the same file.
type terminalInput struct{ *os.File }

func (terminalInput) Close() error { return nil }

func (m *machine) Start(ctx context.Context, s link.Start) (Process, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if s.Root {
		if err := m.root.begin(threads{}); err != nil {
			return nil, fmt.Errorf("no root in this run: %w", err)
		}
		asRoot.Store(true)
	}
	if err := putAgent(s); err != nil {
		return nil, err
	}
	p := &process{}
	var theirs, ours []*os.File
	closeAll := func(files []*os.File) {
		for _, f := range files {
			_ = f.Close()
		}
	}
	defer func() { closeAll(theirs) }()
	var child [3]*os.File
	err := asProgram(func() error {
		if s.Terminal != nil {
			master, slave, err := openTerminal(*s.Terminal)
			if err != nil {
				return err
			}
			ours, theirs = []*os.File{master}, []*os.File{slave}
			child = [3]*os.File{slave, slave, slave}
			p.in, p.out, p.console = terminalInput{master}, master, master
			return nil
		}
		if s.Input {
			r, w, err := os.Pipe()
			if err != nil {
				return err
			}
			ours, theirs = append(ours, w), append(theirs, r)
			child[0], p.in = r, w
		} else {
			null, err := os.Open(os.DevNull)
			if err != nil {
				return err
			}
			theirs = append(theirs, null)
			child[0] = null
		}
		for i, f := range []**os.File{&p.out, &p.err} {
			r, w, err := os.Pipe()
			if err != nil {
				return err
			}
			ours, theirs = append(ours, r), append(theirs, w)
			child[i+1], *f = w, r
		}
		return nil
	})
	if err != nil {
		closeAll(ours)
		return nil, err
	}
	if s.ID == forFiles {
		m.filesMu.Lock() // so that Halt finds it with its name
		defer m.filesMu.Unlock()
	}
	p.cmd, err = launch(ctx, s, child)
	if err != nil {
		closeAll(ours)
		return nil, err
	}
	if s.ID == forFiles {
		pid := p.cmd.Process.Pid
		if m.files == nil {
			m.files = map[int]bool{}
		}
		m.files[pid] = true
		p.ended = func() {
			m.filesMu.Lock()
			defer m.filesMu.Unlock()
			delete(m.files, pid)
		}
	}
	return p, nil
}

// Halt implements Machine. What was started first stands still first and goes on last: a shell that saw its command stand still
// would take it for one that somebody stopped by hand.
func (m *machine) Halt(on bool) error {
	const looks = 20
	for range looks {
		all, err := run.Processes()
		if err != nil {
			return err
		}
		slices.SortFunc(all, func(a, b run.ProcInfo) int { return cmp.Or(cmp.Compare(a.Start, b.Start), cmp.Compare(a.Pid, b.Pid)) })
		if !on {
			slices.Reverse(all)
		}
		changed := false
		for _, p := range all {
			m.filesMu.Lock()
			files := m.files[p.Pgrp]
			m.filesMu.Unlock()
			stands := p.State == 'T' || p.State == 't'
			if files || p.Pgrp == unix.Getpgrp() || p.State == 'Z' || p.State == 'X' || stands == on {
				continue
			}
			sig := syscall.SIGCONT
			if on {
				sig = syscall.SIGSTOP
			}
			if signalAs(p.Pid, sig) == nil { // another user's is not the program's
				changed = true
			}
		}
		if !changed {
			return nil
		}
		time.Sleep(5 * time.Millisecond)
	}
	return errors.New("new processes came all the time")
}

// openTerminal runs inside asProgram: a terminal belongs to the user that opens it.
func openTerminal(size link.Size) (master, slave *os.File, err error) {
	fd, err := unix.Open("/dev/ptmx", unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, fmt.Errorf("a terminal: %w", err)
	}
	master = os.NewFile(uintptr(fd), "terminal")
	if err = unix.IoctlSetPointerInt(fd, unix.TIOCSPTLCK, 0); err == nil {
		var n int
		if n, err = unix.IoctlGetInt(fd, unix.TIOCGPTN); err == nil {
			var sfd int
			if sfd, err = unix.Open(fmt.Sprintf("/dev/pts/%d", n), unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC, 0); err == nil {
				slave = os.NewFile(uintptr(sfd), "terminal of the program") // in blocking mode, as a program expects
				if err = setSize(master, size); err == nil {
					return master, slave, nil
				}
				_ = slave.Close()
			}
		}
	}
	_ = master.Close()
	return nil, nil, fmt.Errorf("a terminal: %w", err)
}

func setSize(master *os.File, s link.Size) error {
	rc, err := master.SyscallConn()
	if err != nil {
		return err
	}
	var inner error
	if err := rc.Control(func(fd uintptr) {
		inner = unix.IoctlSetWinsize(int(fd), unix.TIOCSWINSZ, &unix.Winsize{Row: s.Rows, Col: s.Columns})
	}); err != nil {
		return err
	}
	return inner
}
