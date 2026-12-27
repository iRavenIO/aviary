package confine

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// The test binary starts itself again as a program that closes itself in and
// then tries one forbidden thing. These say what it does.
const (
	envTry    = "AVIARY_CONFINE_TRY"
	envList   = "AVIARY_CONFINE_LIST"   // a helper, or "none" for the control
	envThread = "AVIARY_CONFINE_THREAD" // early or late
	envTarget = "AVIARY_CONFINE_TARGET" // a TCP address, or a socket's path
)

func TestMain(m *testing.M) {
	if try := os.Getenv(envTry); try != "" {
		os.Exit(child(try))
	}
	os.Exit(m.Run())
}

func raw(nr uintptr, a ...uintptr) error {
	var args [6]uintptr
	copy(args[:], a)
	if _, _, e := unix.RawSyscall6(nr, args[0], args[1], args[2], args[3], args[4], args[5]); e != 0 {
		return e
	}
	return nil
}

func newSocket(family, kind int) func() error {
	return func() error {
		fd, err := unix.Socket(family, kind, 0)
		if err == nil {
			_ = unix.Close(fd)
		}
		return err
	}
}

// earlierSocket is made before the filter, to show that a socket that is
// left over cannot be connected either.
var earlierSocket = -1

type attempt struct {
	do func() error
	// control: without a filter the attempt does not end in EPERM, so the
	// refusal is the filter's. The others need a right the test may lack.
	control bool
}

var attempts = map[string]attempt{
	"dial TCP": {func() error {
		c, err := net.DialTimeout("tcp", os.Getenv(envTarget), 5*time.Second)
		if err == nil {
			_ = c.Close()
		}
		return err
	}, true},
	"dial another pair's socket": {func() error {
		c, err := net.Dial("unix", os.Getenv(envTarget))
		if err == nil {
			_ = c.Close()
		}
		return err
	}, true},
	"dial an abstract socket": {func() error {
		_, err := net.Dial("unix", "@aviary-confine-test")
		return err
	}, true},
	"connect a socket from before": {func() error {
		return unix.Connect(earlierSocket, &unix.SockaddrInet4{Port: 9, Addr: [4]byte{127, 0, 0, 1}})
	}, true},
	"socket IPv4 stream":   {newSocket(unix.AF_INET, unix.SOCK_STREAM), true},
	"socket IPv4 datagram": {newSocket(unix.AF_INET, unix.SOCK_DGRAM), true},
	"socket IPv6 stream":   {newSocket(unix.AF_INET6, unix.SOCK_STREAM), true},
	"socket Unix":          {newSocket(unix.AF_UNIX, unix.SOCK_STREAM), true},
	"socket netlink":       {newSocket(unix.AF_NETLINK, unix.SOCK_RAW), true},
	"socket packet":        {newSocket(unix.AF_PACKET, unix.SOCK_RAW), false},
	"socket vsock":         {newSocket(unix.AF_VSOCK, unix.SOCK_STREAM), true},
	"pair of datagrams": {func() error {
		_, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
		return err
	}, true},
	"io_uring":        {func() error { return raw(unix.SYS_IO_URING_SETUP, 1) }, false},
	"second filter":   {func() error { return raw(unix.SYS_SECCOMP, unix.SECCOMP_SET_MODE_FILTER) }, true},
	"filter by prctl": {func() error { return raw(unix.SYS_PRCTL, unix.PR_SET_SECCOMP, unix.SECCOMP_MODE_FILTER) }, true},
	"start a program": {func() error { return unix.Exec("/nothing", nil, nil) }, true},
	"clone3":          {func() error { return raw(unix.SYS_CLONE3) }, true},
	"new namespaces":  {func() error { return raw(unix.SYS_UNSHARE, unix.CLONE_NEWUSER) }, false},
	"open a file":     {func() error { _, err := os.ReadFile("/proc/self/status"); return err }, true},
	"memory file":     {func() error { _, err := unix.MemfdCreate("x", 0); return err }, true},
	"memory to run": {func() error {
		_, err := unix.Mmap(-1, 0, 4096, unix.PROT_READ|unix.PROT_EXEC, unix.MAP_ANON|unix.MAP_PRIVATE)
		return err
	}, true},
	"signal a parent":  {func() error { return unix.Kill(os.Getppid(), 0) }, true},
	"read a parent":    {func() error { return raw(unix.SYS_PROCESS_VM_READV, uintptr(os.Getpid())) }, true},
	"trace":            {func() error { return raw(unix.SYS_PTRACE, 0xffff, 1) }, false},
	"take a peer's fd": {func() error { return raw(unix.SYS_PIDFD_OPEN, uintptr(os.Getpid())) }, true},
}

// threads runs f on n threads that all live at the same time.
func threads(n int, start <-chan struct{}, f func() error) (wait func() []error) {
	errs := make([]error, n)
	var ready, done sync.WaitGroup
	ready.Add(n)
	done.Add(n)
	for i := range n {
		go func() {
			defer done.Done()
			runtime.LockOSThread()
			defer runtime.UnlockOSThread()
			ready.Done()
			<-start
			errs[i] = f()
		}()
	}
	ready.Wait()
	return func() []error { done.Wait(); return errs }
}

const manyThreads = 24

func child(try string) int {
	fail := func(err error) int { fmt.Println("failed:", err); return 3 }
	start := make(chan struct{})
	f := func() error { return nil }
	if a, ok := attempts[try]; ok {
		f = a.do
	} else if try != "wait" && try != "work" {
		return fail(errors.New("unknown attempt"))
	}
	var err error
	if earlierSocket, err = unix.Socket(unix.AF_INET, unix.SOCK_STREAM, 0); err != nil {
		return fail(err)
	}
	early := os.Getenv(envThread) == "early"
	var wait func() []error
	if early {
		wait = threads(manyThreads, start, f)
	}
	if h := os.Getenv(envList); h != "none" {
		if err := Apply(Helper(h)); err != nil {
			return fail(err)
		}
	}
	switch try {
	case "work":
		if err := work(); err != nil {
			return fail(err)
		}
		fmt.Println("worked")
		return 0
	case "wait":
		// The parent looks at every thread, then closes the pipe.
		late := threads(manyThreads, start, f)
		fmt.Println("ready")
		_, _ = io.Copy(io.Discard, os.Stdin)
		close(start)
		_, _ = wait(), late()
		return 0
	}
	if !early {
		wait = threads(manyThreads, start, f)
	}
	close(start)
	refused := 0
	errs := wait()
	for _, err := range errs {
		if errors.Is(err, unix.EPERM) {
			refused++
		}
	}
	fmt.Printf("refused %d of %d, first: %v\n", refused, len(errs), errs[0])
	return 0
}

// work is what every helper does all the time: threads, memory, timers and a
// stream handed on. It passes only if the lists are long enough for that.
func work() error {
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		if os.Getenv(envList) == string(Injector) {
			return nil
		}
		return err
	}
	f := os.NewFile(uintptr(fds[0]), "stream")
	c, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		return err
	}
	uc := c.(*net.UnixConn)
	if _, _, err := uc.WriteMsgUnix([]byte("x"), unix.UnixRights(fds[1]), nil); err != nil {
		return err
	}
	for range 20 {
		_ = make([]byte, 8<<20)
		runtime.GC()
	}
	time.Sleep(20 * time.Millisecond)
	return uc.Close()
}

func command(try, list, thread, target string) *exec.Cmd {
	cmd := exec.Command("/proc/self/exe")
	cmd.Env = append(os.Environ(), envTry+"="+try, envList+"="+list, envThread+"="+thread, envTarget+"="+target)
	cmd.Stderr = os.Stderr
	return cmd
}

func needFilter(t *testing.T) {
	t.Helper()
	if err := Supported(); err != nil {
		t.Fatalf("build this test with CGO_ENABLED=0: %v", err)
	}
}

// TestForbidden: av-netstack and av-proxy cannot do any of the attempts, on
// threads from before the filter and on later ones.
func TestForbidden(t *testing.T) {
	needFilter(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	path := filepath.Join(t.TempDir(), "s")
	un, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = un.Close() }()

	for name, a := range attempts {
		if name == "x32" {
			continue // it ends the process: TestX32Ends
		}
		target := ln.Addr().String()
		if strings.Contains(name, "pair's socket") {
			target = path
		}
		all := fmt.Sprintf("refused %d of %d,", manyThreads, manyThreads)
		if a.control {
			out, err := command(name, "none", "late", target).Output()
			if err != nil || !strings.HasPrefix(string(out), "refused 0 of") {
				t.Errorf("%s without a filter: %q, %v", name, out, err)
			}
		}
		for _, h := range []Helper{Netstack, Proxy} {
			for _, thread := range []string{"early", "late"} {
				out, err := command(name, string(h), thread, target).Output()
				if err != nil || !strings.HasPrefix(string(out), all) {
					t.Errorf("%s, %s, %s thread: %q, %v", name, h, thread, out, err)
				}
			}
		}
	}
}

// TestEveryThread reads from the kernel that each thread of a closed in
// program has the filter.
func TestEveryThread(t *testing.T) {
	needFilter(t)
	for _, h := range helpers {
		cmd := command("wait", string(h), "early", "")
		in, err := cmd.StdinPipe()
		if err != nil {
			t.Fatal(err)
		}
		out, err := cmd.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		line, _ := bufio.NewReader(out).ReadString('\n')
		if line != "ready\n" {
			t.Errorf("%s: %q", h, line)
		}
		files, _ := filepath.Glob(fmt.Sprintf("/proc/%d/task/*/status", cmd.Process.Pid))
		if len(files) < 2*manyThreads {
			t.Errorf("%s: only %d threads", h, len(files))
		}
		for _, f := range files {
			status, err := os.ReadFile(f)
			if err != nil || !strings.Contains(string(status), "\nSeccomp:\t2\n") || !strings.Contains(string(status), "\nNoNewPrivs:\t1\n") {
				t.Errorf("%s: %s has no filter: %v", h, f, err)
			}
		}
		_ = in.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("%s: %v", h, err)
		}
	}
}

func TestListsAreLongEnoughToWork(t *testing.T) {
	needFilter(t)
	for _, h := range helpers {
		out, err := command("work", string(h), "late", "").Output()
		if err != nil || string(out) != "worked\n" {
			t.Errorf("%s: %q, %v", h, out, err)
		}
	}
}

// TestX32Ends: the second set of numbers of amd64 ends the process.
func TestX32Ends(t *testing.T) {
	needFilter(t)
	if runtime.GOARCH != "amd64" {
		t.Skip("only amd64 has x32")
	}
	err := command("x32", string(Netstack), "late", "").Run()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != unix.SIGSYS {
		t.Errorf("x32: %v", err)
	}
}

func init() {
	attempts["x32"] = attempt{func() error { return raw(unix.SYS_GETPID | x32) }, false}
}
