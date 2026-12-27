package keeper

import (
	"bufio"
	"context"
	"encoding/binary"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// The real helpers of gateway/, with the descriptors they take on a Mac. In a pod they have named sockets
// and a system call filter in their place, which a Mac has not: that part is not tested here.

var buildHelpers = sync.OnceValues(func() (string, error) {
	dir, err := os.MkdirTemp("", "keeper-helpers-")
	if err != nil {
		return "", err
	}
	for _, args := range [][]string{
		{"-o", dir, "./cmd/av-netstack", "./cmd/av-proxy", "./cmd/av-injector"},
		{"-tags", "aviary_standin", "-o", filepath.Join(dir, "av-injector-standin"), "./cmd/av-injector"},
	} {
		c := exec.Command("go", append([]string{"build"}, args...)...)
		c.Dir = "../../gateway"
		c.Env = append(os.Environ(), "GOWORK=off", "CGO_ENABLED=0")
		c.Stderr = os.Stderr
		if err := c.Run(); err != nil {
			return dir, err
		}
	}
	return dir, nil
})

func TestMain(m *testing.M) {
	code := m.Run()
	if dir, err := buildHelpers(); err == nil {
		_ = os.RemoveAll(dir)
	}
	os.Exit(code)
}

type realHelpers struct {
	conns pod.Conns
	cmds  map[string]*exec.Cmd
	ended map[string]chan error
}

func startReal(t *testing.T, injector string) *realHelpers {
	t.Helper()
	dir, err := buildHelpers()
	if err != nil {
		t.Fatal(err)
	}
	rules, err := filepath.Abs("../../apps/Aviary/Resources/rules")
	if err != nil {
		t.Fatal(err)
	}
	between := func() (*os.File, *os.File) {
		fds := sockets(t, syscall.SOCK_STREAM)
		return os.NewFile(uintptr(fds[0]), "a"), os.NewFile(uintptr(fds[1]), "b")
	}
	h := &realHelpers{cmds: map[string]*exec.Cmd{}, ended: map[string]chan error{}}
	np1, np2 := between()
	pi1, pi2 := between()
	begin := func(name string, c *pod.Conn, first []*os.File, args ...string) {
		var control, records *os.File
		c.Control, control = socketPair(t, syscall.SOCK_STREAM)
		c.Records, records = socketPair(t, syscall.SOCK_STREAM)
		cmd := exec.Command(filepath.Join(dir, name), args...)
		cmd.ExtraFiles = append(first, control, records)
		log := &strings.Builder{}
		cmd.Stderr = log
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		for _, f := range cmd.ExtraFiles {
			_ = f.Close()
		}
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		h.cmds[name], h.ended[name] = cmd, done
		t.Cleanup(func() {
			_ = cmd.Process.Kill()
			if t.Failed() {
				select {
				case <-done:
				case <-time.After(5 * time.Second):
				}
				t.Logf("%s said:\n%s", name, log)
			}
		})
	}
	const id = "run_01ARYZ6S410000000000000000"
	var frames *os.File
	h.conns.Netstack.Frames, frames = socketPair(t, syscall.SOCK_DGRAM)
	begin("av-netstack", &h.conns.Netstack, []*os.File{frames, np1},
		"--vm-fd", "3", "--proxy-fd", "4", "--control-fd", "5", "--record-fd", "6", "--mac", testMAC)
	begin("av-proxy", &h.conns.Proxy, []*os.File{np2, pi1},
		"--netstack-fd", "3", "--injector-fd", "4", "--control-fd", "5", "--record-fd", "6", "--rules", rules, "--run-id", id)
	begin(injector, &h.conns.Injector, []*os.File{pi2},
		"--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id", id)
	return h
}

var (
	guestMAC  = []byte{2, 0, 0, 0, 0, 1}
	guestIP   = []byte{192, 168, 127, 2}
	gatewayIP = []byte{192, 168, 127, 1}
)

func arpRequest() []byte {
	f := append([]byte{0xff, 0xff, 0xff, 0xff, 0xff, 0xff}, guestMAC...)
	f = append(f, 8, 6, 0, 1, 8, 0, 6, 4, 0, 1)
	f = append(append(f, guestMAC...), guestIP...)
	return append(append(f, 0, 0, 0, 0, 0, 0), gatewayIP...)
}

// udpTo is a datagram to an address outside, sent to the link address gw.
func udpTo(gw, ip []byte, port uint16) []byte {
	h := []byte{0x45, 0, 0, 32, 0, 1, 0, 0, 64, 17, 0, 0}
	h = append(append(h, guestIP...), ip...)
	sum := uint32(0)
	for i := 0; i < len(h); i += 2 {
		sum += uint32(binary.BigEndian.Uint16(h[i:]))
	}
	for sum > 0xffff {
		sum = sum&0xffff + sum>>16
	}
	binary.BigEndian.PutUint16(h[10:], ^uint16(sum))
	u := binary.BigEndian.AppendUint16([]byte{0x9c, 0x40}, port)
	u = append(u, 0, 12, 0, 0, 'd', 'a', 't', 'a')
	f := append(append(append([]byte{}, gw...), guestMAC...), 8, 0)
	return append(append(f, h...), u...)
}

func realBench(t *testing.T, injector, host string) (*bench, *realHelpers, chan *link.Stream) {
	h := startReal(t, injector)
	if injector != "av-injector" { // the stand-in, whose hosts are relayed
		h.conns.Proxy.Control, h.conns.Injector.Control = relayed{h.conns.Proxy.Control, host}, relayed{h.conns.Injector.Control, host}
	}
	tunnel := make(chan *link.Stream, 1)
	body := strings.TrimSuffix(request, "}") + `,"settings":{"run.network.allow":["` + host + `"]}}`
	b := newBench(t, body, &guest{onConfig: func(g *guest, _ link.Configure) { tunnel <- g.open(link.TunnelChannel, "") }, onStart: stays}, func(c *Config) {
		c.Connect = func(context.Context) (*pod.Conns, error) { return &h.conns, nil }
	})
	return b, h, tunnel
}

func TestWithTheRealHelpers(t *testing.T) {
	t.Parallel()
	b, h, tunnel := realBench(t, "av-injector", "example.com")
	b.until(run.Running)
	s := <-tunnel
	if err := link.WritePacket(s, arpRequest()); err != nil {
		t.Fatal(err)
	}
	r := bufio.NewReader(s)
	var gw []byte
	for gw == nil {
		f, err := link.ReadPacket(r, make([]byte, link.MaxPacket))
		if err != nil {
			t.Fatal(err)
		}
		if f[12] == 8 && f[13] == 6 && f[21] == 2 { // an answer
			gw = f[6:12]
		}
	}
	// Something that no rule allows: the gateway stops it and says so.
	if err := link.WritePacket(s, udpTo(gw, []byte{192, 0, 2, 1}, 9999)); err != nil {
		t.Fatal(err)
	}
	go func() { _, _ = io.Copy(io.Discard, r) }()
	limit := time.Now().Add(time.Minute)
	for !strings.Contains(b.core.text(), `"helper":"av-netstack"`) {
		if time.Now().After(limit) {
			t.Fatalf("the refused packet is not in the log:\n%s", b.core.text())
		}
		time.Sleep(50 * time.Millisecond)
	}
	b.k.Driver().Stop(context.Background(), run.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"})
	b.ends(run.Interrupted, run.EndStopped)
	if b.err != nil {
		t.Error(b.err)
	}
	for name, ended := range h.ended {
		select {
		case err := <-ended:
			if err != nil {
				t.Errorf("%s ended with %v", name, err)
			}
			ended <- err
		case <-time.After(time.Minute):
			t.Errorf("%s still runs", name)
		}
	}
	if !strings.Contains(b.g.config.CertificateAuthority, "BEGIN CERTIFICATE") {
		t.Error("the machine did not get the certificate of the real proxy")
	}
}

func TestARealHelperIsKilled(t *testing.T) {
	t.Parallel()
	for _, name := range []string{"av-netstack", "av-proxy", "av-injector"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			b, h, _ := realBench(t, "av-injector", "example.com")
			b.until(run.Running)
			_ = h.cmds[name].Process.Kill()
			b.ends(run.Interrupted, run.EndKeeperLost)
			if b.g.stops != 1 {
				t.Error("the program was not ended")
			}
		})
	}
}
