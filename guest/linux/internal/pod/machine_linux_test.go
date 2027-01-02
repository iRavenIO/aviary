//go:build linux && podroot

// These tests need a container of their own: Linux, root, the capabilities NET_ADMIN, MKNOD, SETUID and
// SETGID and no other, an interface with a default route, and the programs ip and nft. They change the
// network of the place they run in. See README.md.

package pod

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
	"golang.org/x/sys/unix"
)

// The tests stand in for the guest program, which launch starts again, and for Init: as the first process of a
// container they run in a child, and the first one reaps. Without that a killed process stays there as
// a zombie, and SignalAll never says that all are gone.
func init() {
	podMain = func() {
		if len(os.Args) == 2 && os.Args[1] == LaunchCommand {
			os.Exit(Launch())
		}
		if os.Getpid() != 1 {
			return
		}
		p, err := os.StartProcess(ownFile, os.Args, &os.ProcAttr{Env: os.Environ(), Files: []*os.File{os.Stdin, os.Stdout, os.Stderr}})
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		os.Exit(reap(p.Pid))
	}
}

func TestTheFirstProcessReaps(t *testing.T) {
	m := &machine{}
	out, _ := runAs(t, m, script(`sleep 0.1 > /dev/null 2>&1 & echo $!`))
	pid := strings.TrimSpace(out)
	if pid == "" {
		t.Fatal("no process was left behind")
	}
	eventually(t, "the orphan is reaped", func() bool { _, err := os.Stat("/proc/" + pid); return os.IsNotExist(err) })
}

// outside is an address that is behind the pod's interface. Nobody has to answer there.
var outside = netip.MustParseAddrPort("192.0.2.10:7443")

func runAs(t *testing.T, m *machine, s link.Start) (out string, status int) {
	t.Helper()
	p, err := m.Start(within(t), s)
	if err != nil {
		t.Fatal(err)
	}
	o, e := p.Outputs()
	var errText []byte
	done := make(chan struct{})
	go func() {
		defer close(done)
		if e != nil {
			errText, _ = io.ReadAll(e)
		}
	}()
	b, _ := io.ReadAll(o)
	<-done
	status, _ = p.Wait()
	return string(b) + string(errText), status
}

func script(text string) link.Start {
	return link.Start{ID: "x", Argv: []string{"sh", "-c", text}, Dir: "/", Env: []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin"}}
}

func TestTheProgramInAPod(t *testing.T) {
	if err := hide(); err != nil {
		t.Fatal(err)
	}
	m := &machine{keeper: outside}
	dev, err := m.Build(context.Background(), link.Configure{MAC: "02:00:00:00:00:01"})
	// container.sh says so, and the test does not find out by itself: a container that lost a right by mistake
	// must not pass.
	if os.Getenv("PODROOT_ORDINARY") != "" {
		if dev != nil || !errors.Is(err, unix.EPERM) || !strings.Contains(err.Error(), "make "+tunPath) {
			t.Fatalf("without the rights of the pod the guest must be refused its device: %v", err)
		}
		return
	}
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(tunPath); !os.IsNotExist(err) {
		t.Errorf("%s is still there: %v", tunPath, err)
	}

	t.Run("no right is left", func(t *testing.T) {
		out, _ := runAs(t, m, script(`grep -E "^(Uid|Gid|Groups|NoNewPrivs|Cap(Inh|Prm|Eff|Amb))" /proc/self/status`))
		for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
			f := strings.Fields(line)
			ok := false
			switch f[0] {
			case "Uid:", "Gid:":
				ok = strings.Join(f[1:], " ") == "1000 1000 1000 1000"
			case "Groups:":
				ok = len(f) == 1
			case "NoNewPrivs:":
				ok = f[1] == "1"
			default:
				ok = strings.Trim(f[1], "0") == ""
			}
			if !ok {
				t.Error(line)
			}
		}
		if n := strings.Count(out, "\n"); n != 8 {
			t.Errorf("%d lines:\n%s", n, out)
		}
	})

	t.Run("the program goes first when memory runs out", func(t *testing.T) {
		if out, _ := runAs(t, m, script("cat /proc/self/oom_score_adj")); out != "1000\n" {
			t.Error(out)
		}
	})

	t.Run("no socket goes past the pod's network", func(t *testing.T) {
		// Written out for python3 or perl, whichever is there. A child of a child has the filter too.
		for _, family := range []int{unix.AF_VSOCK, unix.AF_PACKET, unix.AF_ALG, unix.AF_BLUETOOTH} {
			out, _ := runAs(t, m, script(fmt.Sprintf(`perl -e 'socket(my $s, %d, 1, 0) or die "refused: ".($!+0)."\n"; print "open\n"'`, family)))
			if !strings.Contains(out, "refused: 97") {
				t.Errorf("the family %d: %s", family, out)
			}
		}
		for _, family := range []int{unix.AF_UNIX, unix.AF_INET, unix.AF_INET6, unix.AF_NETLINK} {
			kind := unix.SOCK_DGRAM
			if out, status := runAs(t, m, script(fmt.Sprintf(`perl -e 'socket(my $s, %d, %d, 0) or die "refused: $!\n"'`, family, kind))); status != 0 {
				t.Errorf("the family %d: %s", family, out)
			}
		}
		if out, _ := runAs(t, m, script(`grep ^Seccomp: /proc/self/status`)); strings.Join(strings.Fields(out), " ") != "Seccomp: 2" {
			t.Error(out)
		}
	})

	t.Run("the keys and the sockets of the link are out of reach", func(t *testing.T) {
		folder := linkFolder(t)
		if err := os.Chmod(folder, 0o755); err != nil {
			t.Fatal(err)
		}
		if out, status := runAs(t, m, script("cat "+folder+"/"+keyFile)); status == 0 || strings.Contains(out, "PRIVATE") {
			t.Errorf("the key was read: %d %s", status, out)
		}
		// A descriptor that was opened without close-on-exec must not get through either.
		fd, err := unix.Socket(unix.AF_INET, unix.SOCK_STREAM, 0)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = unix.Close(fd) }()
		out, _ := runAs(t, m, script(`ls /proc/self/fd | wc -l; ls -l /proc/$PPID/fd; cat /proc/$PPID/environ; cat /proc/$PPID/maps`))
		if n, _, _ := strings.Cut(out, "\n"); strings.TrimSpace(n) != "4" { // 0, 1, 2 and the one of ls
			t.Errorf("descriptors: %s", out)
		}
		if strings.Contains(out, "socket:") || strings.Contains(out, "r-xp") {
			t.Errorf("the guest program can be looked into: %s", out)
		}
	})

	t.Run("the network cannot be changed", func(t *testing.T) {
		before, err := runCommand(context.Background(), "", ipProgram, "route", "show", "table", "all")
		if err != nil {
			t.Fatal(err)
		}
		for _, c := range []string{
			"ip link del aviary0", "ip link set aviary0 down", "ip route del default", "ip route add 1.1.1.1/32 dev eth0",
			"ip addr add 10.9.9.9/32 dev aviary0", "nft flush ruleset", "nft delete table inet aviary",
			"mkdir -p /dev/net && mknod /dev/net/tun c 10 200", "ip tuntap add dev aviary0 mode tap",
			"unshare -n true", "kill -9 1", "kill -9 $PPID",
		} {
			if out, status := runAs(t, m, script(c)); status == 0 {
				t.Errorf("%s worked: %s", c, out)
			}
		}
		after, err := runCommand(context.Background(), "", ipProgram, "route", "show", "table", "all")
		if err != nil || after != before {
			t.Errorf("the routes changed:\n%s\n%s", before, after)
		}
	})

	t.Run("a packet past the tunnel is dropped and counted", func(t *testing.T) {
		before, err := m.Drops(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		// To the keeper itself, over the one way the filter leaves open for root.
		if _, status := runAs(t, m, script("timeout 2 bash -c 'echo > /dev/tcp/"+outside.Addr().String()+"/7443'")); status == 0 {
			t.Error("the program reached the keeper")
		}
		if after, err := m.Drops(context.Background()); err != nil || after <= before {
			t.Errorf("the count went from %d to %d, %v", before, after, err)
		}
	})

	t.Run("a pulled device sends nothing", func(t *testing.T) {
		if err := dev.Carrier(true); err != nil {
			t.Fatal(err)
		}
		saw := make(chan []byte, 1000)
		go func() {
			for buf := make([]byte, link.MaxPacket+1); ; {
				n, err := dev.Read(buf)
				if err != nil {
					return
				}
				saw <- bytes.Clone(buf[:n])
			}
		}()
		send := func() {
			c, err := net.Dial("udp", "192.168.127.1:53")
			if err != nil {
				t.Fatal(err)
			}
			_, _ = c.Write([]byte("x"))
			_ = c.Close()
		}
		send()
		select {
		case <-saw:
		case <-time.After(patience):
			t.Fatal("nothing came through the device")
		}
		if err := dev.Carrier(false); err != nil {
			t.Fatal(err)
		}
		time.Sleep(2 * time.Second) // the kernel takes a moment, in which the tunnel throws away what comes
		for len(saw) > 0 {
			<-saw
		}
		send()
		select {
		case p := <-saw:
			t.Errorf("a packet came: %x", p)
		case <-time.After(2 * time.Second):
		}
	})
}

func TestTheTerminalBelongsToTheProgram(t *testing.T) {
	m := &machine{}
	s := script(`[ "$(stat -c %u $(tty))" = 1000 ] && : > $(tty) && stty size`)
	s.Terminal, s.Input = &link.Size{Columns: 91, Rows: 17}, true
	if out, status := runAs(t, m, s); status != 0 || !strings.Contains(out, "17 91") {
		t.Errorf("%d %s", status, out)
	}
	// The same for the pipes: a program may open its output again by name.
	if out, status := runAs(t, m, script("echo x > /dev/stdout")); status != 0 || out != "x\n" {
		t.Errorf("%d %q", status, out)
	}
}

func TestSignalAllEndsWhatIsLeftBehind(t *testing.T) {
	m := &machine{}
	if _, status := runAs(t, m, script(`(trap "" TERM; exec setsid sleep 1000) > /dev/null 2>&1 &`)); status != 0 {
		t.Fatal(status)
	}
	if err := m.SignalAll(0); err != nil {
		t.Fatalf("nothing is left: %v", err)
	}
	eventually(t, "all are gone", func() bool { return m.SignalAll(syscall.SIGKILL) == syscall.ESRCH })
	if unix.Geteuid() != 0 {
		t.Error("root's rights did not come back")
	}
}

// Files are written as the program's user, and the base is out of its reach.
func TestFilesBelongToTheProgram(t *testing.T) {
	work, state := "/tmp/files-test", t.TempDir()+"/state"
	if err := errors.Join(os.Mkdir(work, 0o755), os.Chmod("/tmp", 0o777|os.ModeSticky)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(work) })
	m := &machine{keeper: outside}
	put := func(path string) link.Message {
		t.Helper()
		g := NewGuest(Config{Machine: m, State: state})
		s := &session{guest: g, ctx: context.Background()}
		h, err := s.helper(link.Put{Path: path})
		if err != nil {
			t.Fatal(err)
		}
		defer h.finish()
		if _, err := h.Input().Write(oneFile(t, "a", "x")); err != nil {
			t.Fatal(err)
		}
		answer, err := link.ReadMessage(h.out, link.FilesChannel, link.GuestSide)
		if err != nil {
			t.Fatal(err)
		}
		return answer
	}
	if f, is := put(work).(link.Failed); !is {
		t.Errorf("it wrote into a folder of root: %+v", f)
	}
	if got := put("/tmp/files-test-own"); got != (link.Done{}) {
		t.Fatalf("%+v", got)
	}
	t.Cleanup(func() { _ = os.RemoveAll("/tmp/files-test-own") })
	fi, err := os.Stat("/tmp/files-test-own/a")
	if err != nil {
		t.Fatal(err)
	}
	if st := fi.Sys().(*syscall.Stat_t); st.Uid != 1000 || st.Gid != 1000 {
		t.Errorf("it belongs to %d:%d", st.Uid, st.Gid)
	}
	if err := errors.Join(ownFolder(state), os.WriteFile(state+"/0", []byte("base"), 0o644)); err != nil {
		t.Fatal(err)
	}
	if out, status := runAs(t, m, script("cat "+state+"/0")); status == 0 || strings.Contains(out, "base") {
		t.Errorf("the program read the base: %q", out)
	}
}

// Every process stands still, also one in a session of its own, but for the one that carries files. Then all go on.
func TestEveryProcessStandsStillAndGoesOn(t *testing.T) {
	m := &machine{}
	start := func(id, text string) Process {
		s := script(text)
		s.ID = id
		p, err := m.Start(context.Background(), s)
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	program := start(link.MainExec, `setsid sleep 1000 & sleep 1000 & wait`)
	files := start(forFiles, `exec sleep 1000`)
	states := func() (standing, going int) {
		all, err := run.Processes()
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range all {
			switch {
			case p.UID != programUID || p.State == 'Z':
			case p.State == 'T':
				standing++
			default:
				going++
			}
		}
		return standing, going
	}
	eventually(t, "all have started", func() bool { _, going := states(); return going == 4 })
	if err := m.Halt(true); err != nil {
		t.Fatal(err)
	}
	if standing, going := states(); standing != 3 || going != 1 {
		t.Errorf("%d stand still and %d do not", standing, going)
	}
	if err := m.Halt(false); err != nil {
		t.Fatal(err)
	}
	if standing, _ := states(); standing != 0 {
		t.Errorf("%d still stand", standing)
	}
	eventually(t, "all are gone", func() bool { return m.SignalAll(syscall.SIGKILL) == syscall.ESRCH })
	_, _ = program.Wait()
	_, _ = files.Wait()
}
