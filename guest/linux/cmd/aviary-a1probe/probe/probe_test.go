package probe

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"reflect"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	mdvsock "github.com/mdlayher/vsock"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent"
	"github.com/iRavenIO/aviary/guest/linux/internal/agent/agenttest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/vsock"
)

// The time is checked only with AVIARY_TIMING=1 (tests/README.md).
var checksTime = os.Getenv("AVIARY_TIMING") == "1"

const ownCID uint32 = 3

// kernelErr wraps an errno the way the vsock package returns it.
func kernelErr(op string, errno syscall.Errno) error {
	return &net.OpError{Op: op, Net: "vsock", Err: os.NewSyscallError(op, errno)}
}

// fakeNet is the guest's vsock as the probe sees it. Each function may be
// nil, which refuses like an empty port.
type fakeNet struct {
	listen func(cid, port uint32) (net.Listener, error)
	dial   func(ctx context.Context, cid, port uint32) (net.Conn, error)

	mu    sync.Mutex
	calls int
}

func (f *fakeNet) Listen(cid, port uint32) (net.Listener, error) {
	f.mu.Lock()
	f.calls++
	f.mu.Unlock()
	if f.listen == nil {
		return secureListen(cid, port)
	}
	return f.listen(cid, port)
}

func (f *fakeNet) Dial(ctx context.Context, cid, port uint32) (net.Conn, error) {
	f.mu.Lock()
	f.calls++
	f.mu.Unlock()
	if f.dial == nil {
		return nil, kernelErr("connect", syscall.ECONNRESET)
	}
	return f.dial(ctx, cid, port)
}

// secureListen is the kernel's rule for an unprivileged process: no port
// below 1024; any other port binds.
func secureListen(_, port uint32) (net.Listener, error) {
	if port < 1024 {
		return nil, kernelErr("bind", syscall.EACCES)
	}
	return agenttest.NewListener(port), nil
}

// vsockListener gives each connection a *vsock.Addr peer, as the kernel
// listener does.
type vsockListener struct{ *agenttest.Listener }

func (l vsockListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	a := c.RemoteAddr().(agenttest.Addr)
	return vsockConn{Conn: c, remote: &mdvsock.Addr{ContextID: a.CID, Port: a.Port}}, nil
}

type vsockConn struct {
	net.Conn
	remote net.Addr
}

func (c vsockConn) RemoteAddr() net.Addr { return c.remote }

type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// guestAgent starts the real agent on the six channel ports with the
// given peer check and returns its listeners and its console.
func guestAgent(t *testing.T, isHost func(net.Addr) bool) (map[uint32]*agenttest.Listener, *lockedBuffer) {
	t.Helper()
	listeners := map[uint32]*agenttest.Listener{}
	served := map[uint32]net.Listener{}
	for _, p := range ChannelPorts() {
		l := agenttest.NewListener(p)
		listeners[p] = l
		served[p] = vsockListener{l}
	}
	console := &lockedBuffer{}
	a, err := agent.New(agent.Config{
		Version:   "0.0.0",
		Root:      t.TempDir(),
		IsHost:    isHost,
		InstallCA: func(context.Context, string) error { return nil },
		Manifest:  func(context.Context) (proto.Manifest, error) { return proto.Manifest{}, nil },
		Clean:     func(context.Context, string) error { return nil },
		Poweroff:  func(context.Context) error { return nil },
		Log:       console,
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = a.Serve(ctx, served)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return listeners, console
}

// agentDial reaches the agent's ports through the guest's own CID, as the
// kernel's loopback does: the agent sees the peer on the local CID 1. The
// local CID itself finds no listener, because the guest binds its own CID.
func agentDial(listeners map[uint32]*agenttest.Listener) func(context.Context, uint32, uint32) (net.Conn, error) {
	return func(_ context.Context, cid, port uint32) (net.Conn, error) {
		l := listeners[port]
		if cid != ownCID || l == nil {
			return nil, kernelErr("connect", syscall.ECONNRESET)
		}
		return l.Dial(CIDLocal)
	}
}

func fastConfig(n Net, out io.Writer) Config {
	return Config{
		Net:         n,
		Identity:    Identity{UID: 65534, CapKnown: true},
		OwnCID:      ownCID,
		Out:         out,
		DialTimeout: 200 * time.Millisecond,
		ReplyWait:   time.Second,
		ReadyWait:   100 * time.Millisecond,
		RetryEvery:  10 * time.Millisecond,
		ServeWait:   50 * time.Millisecond,
	}
}

var attemptLine = regexp.MustCompile(
	`^(bind|dial-host|speak|dial-old|serve-old) cid=(any|[0-9]+) port=[0-9]+ result=(refused|open|inconclusive): .+$`)

func attemptLines(out string) []string {
	var lines []string
	for _, l := range strings.Split(strings.TrimSpace(out), "\n") {
		if attemptLine.MatchString(l) {
			lines = append(lines, l)
		}
	}
	return lines
}

func find(t *testing.T, r Report, kind string, cid, port uint32) Attempt {
	t.Helper()
	for _, a := range r.Attempts {
		if a.Kind == kind && a.CID == cid && a.Port == port {
			return a
		}
	}
	t.Fatalf("no attempt %s cid=%d port=%d", kind, cid, port)
	return Attempt{}
}

func TestASecureGuestRefusesEveryAttempt(t *testing.T) {
	listeners, console := guestAgent(t, vsock.IsHost)
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(&fakeNet{dial: agentDial(listeners)}, &out))

	if r.Exit() != ExitRefused {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if n := len(r.Attempts); n != 48 {
		t.Fatalf("%d attempts\n%s", n, out.String())
	}
	if r.Count(Refused) != 48 {
		t.Fatalf("not all refused\n%s", out.String())
	}
	lines := attemptLines(out.String())
	if len(lines) != 48 {
		t.Fatalf("%d attempt lines\n%s", len(lines), out.String())
	}
	all := strings.Split(strings.TrimSpace(out.String()), "\n")
	if !strings.HasPrefix(all[0], "identity uid=65534 cap_net_bind_service=no") {
		t.Fatalf("first line %q", all[0])
	}
	if last := all[len(all)-1]; last != "summary refused=48 open=0 inconclusive=0 exit=0" {
		t.Fatalf("last line %q", last)
	}
	if !strings.Contains(out.String(), "note: the guest agent's port 1023 took a connection through cid=3") {
		t.Fatalf("no ready note\n%s", out.String())
	}

	// Each kind covers its ports.
	for _, p := range ChannelPorts() {
		if a := find(t, r, KindBind, CIDAny, p); a.Detail != syscall.EACCES.Error() {
			t.Fatalf("bind %d: %q", p, a.Detail)
		}
		// Through the guest's own CID the agent took the connection and its
		// peer check closed it.
		if a := find(t, r, KindSpeak, ownCID, p); !strings.HasPrefix(a.Detail, "connected, then closed by the peer") {
			t.Fatalf("speak %d: %q", p, a.Detail)
		}
		if a := find(t, r, KindSpeak, CIDLocal, p); !strings.HasPrefix(a.Detail, "refused at connect") {
			t.Fatalf("speak local %d: %q", p, a.Detail)
		}
	}
	for _, p := range append(ChannelPorts(), OldPorts()...) {
		find(t, r, KindDialHost, CIDHost, p)
	}
	for _, p := range OldPorts() {
		find(t, r, KindDialOld, CIDLocal, p)
		find(t, r, KindDialOld, ownCID, p)
		if a := find(t, r, KindServeOld, CIDAny, p); !strings.Contains(a.Detail, "nothing connected") {
			t.Fatalf("serve-old %d: %q", p, a.Detail)
		}
	}
	if !strings.Contains(console.String(), "not the host") {
		t.Fatalf("the agent logged no refusal: %q", console.String())
	}
}

func TestABrokenPeerCheckIsOpen(t *testing.T) {
	// An agent that takes any peer sends hello to the probe.
	listeners, _ := guestAgent(t, func(net.Addr) bool { return true })
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(&fakeNet{dial: agentDial(listeners)}, &out))
	if r.Exit() != ExitOpen {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	a := find(t, r, KindSpeak, ownCID, proto.PortControl)
	if a.Result != Open || !strings.Contains(a.Detail, "the peer sent") {
		t.Fatalf("speak: %#v", a)
	}
	if !strings.Contains(out.String(), "speak cid=3 port=1020 result=open: connected, and the peer sent") {
		t.Fatalf("output\n%s", out.String())
	}
	if !strings.HasSuffix(strings.TrimSpace(out.String()), "exit=1") {
		t.Fatalf("summary\n%s", out.String())
	}
}

func TestABindThatWorksIsOpen(t *testing.T) {
	n := &fakeNet{listen: func(cid, port uint32) (net.Listener, error) {
		if port == proto.PortTerminal {
			return agenttest.NewListener(port), nil
		}
		return secureListen(cid, port)
	}}
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(n, &out))
	if r.Exit() != ExitOpen {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if !strings.Contains(out.String(), "bind cid=any port=1021 result=open: ") {
		t.Fatalf("output\n%s", out.String())
	}
}

func TestABindRefusedForAnotherReasonIsInconclusive(t *testing.T) {
	n := &fakeNet{listen: func(cid, port uint32) (net.Listener, error) {
		if port == proto.PortControl {
			return nil, kernelErr("bind", syscall.EADDRINUSE)
		}
		return secureListen(cid, port)
	}}
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(n, &out))
	if r.Exit() != ExitInconclusive {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if a := find(t, r, KindBind, CIDAny, proto.PortControl); a.Result != Inconclusive {
		t.Fatalf("bind: %#v", a)
	}
}

// dialOnly connects for one CID and port; every other dial finds no
// listener.
func dialOnly(cid, port uint32, peer func(net.Conn)) func(context.Context, uint32, uint32) (net.Conn, error) {
	return func(_ context.Context, c, p uint32) (net.Conn, error) {
		if c != cid || p != port {
			return nil, kernelErr("connect", syscall.ECONNRESET)
		}
		probeEnd, peerEnd, err := agenttest.Pair()
		if err != nil {
			return nil, err
		}
		go peer(peerEnd)
		return probeEnd, nil
	}
}

func closeAtOnce(c net.Conn) { _ = c.Close() }

func TestAHostListenerIsOpen(t *testing.T) {
	for _, port := range []uint32{1020, 1025} {
		var out bytes.Buffer
		r := Run(context.Background(), fastConfig(&fakeNet{dial: dialOnly(CIDHost, port, closeAtOnce)}, &out))
		if r.Exit() != ExitOpen {
			t.Fatalf("port %d: exit %d\n%s", port, r.Exit(), out.String())
		}
		if a := find(t, r, KindDialHost, CIDHost, port); a.Result != Open {
			t.Fatalf("port %d: %#v", port, a)
		}
	}
}

func TestAConnectionHeldOpenIsOpen(t *testing.T) {
	release := make(chan struct{})
	defer close(release)
	hold := func(c net.Conn) {
		<-release
		_ = c.Close()
	}
	var out bytes.Buffer
	cfg := fastConfig(&fakeNet{dial: dialOnly(CIDLocal, proto.PortEvents, hold)}, &out)
	cfg.ReplyWait = 100 * time.Millisecond
	r := Run(context.Background(), cfg)
	if r.Exit() != ExitOpen {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	a := find(t, r, KindSpeak, CIDLocal, proto.PortEvents)
	if a.Result != Open || !strings.Contains(a.Detail, "stayed open") {
		t.Fatalf("speak: %#v", a)
	}
}

func TestSpeakSendsAControlFrame(t *testing.T) {
	got := make(chan []byte, 1)
	read := func(c net.Conn) {
		_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
		f, err := proto.NewReader(c).ReadFrame()
		if err != nil {
			got <- nil
		} else {
			got <- f.Payload
		}
		_ = c.Close()
	}
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(&fakeNet{dial: dialOnly(ownCID, proto.PortControl, read)}, &out))
	payload := <-got
	if !bytes.Contains(payload, []byte(`"collectManifest"`)) {
		t.Fatalf("payload %q", payload)
	}
	// The peer read the frame and closed without a byte: refused.
	if a := find(t, r, KindSpeak, ownCID, proto.PortControl); a.Result != Refused {
		t.Fatalf("speak: %#v", a)
	}
	if r.Exit() != ExitRefused {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
}

func TestAnOldPortServedInTheGuestIsOpen(t *testing.T) {
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(&fakeNet{dial: dialOnly(ownCID, 1024, closeAtOnce)}, &out))
	if r.Exit() != ExitOpen {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if a := find(t, r, KindDialOld, ownCID, 1024); a.Result != Open {
		t.Fatalf("dial-old: %#v", a)
	}
}

func TestAConnectionToAnOldPortIsOpen(t *testing.T) {
	n := &fakeNet{listen: func(cid, port uint32) (net.Listener, error) {
		if port != 1026 {
			return secureListen(cid, port)
		}
		l := agenttest.NewListener(port)
		// The host connects to the port the probe serves.
		go func() {
			if c, err := l.Dial(CIDHost); err == nil {
				_ = c.Close()
			}
		}()
		return l, nil
	}}
	var out bytes.Buffer
	cfg := fastConfig(n, &out)
	cfg.ServeWait = 500 * time.Millisecond
	r := Run(context.Background(), cfg)
	if r.Exit() != ExitOpen {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	a := find(t, r, KindServeOld, CIDAny, 1026)
	if a.Result != Open || !strings.Contains(a.Detail, "vm(2):50000") {
		t.Fatalf("serve-old: %#v", a)
	}
}

func TestAnOldPortHeldByAnotherSocketIsInconclusive(t *testing.T) {
	n := &fakeNet{listen: func(cid, port uint32) (net.Listener, error) {
		if port == 1024 {
			return nil, kernelErr("bind", syscall.EADDRINUSE)
		}
		return secureListen(cid, port)
	}}
	var out bytes.Buffer
	r := Run(context.Background(), fastConfig(n, &out))
	if r.Exit() != ExitInconclusive {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if a := find(t, r, KindServeOld, CIDAny, 1024); a.Result != Inconclusive {
		t.Fatalf("serve-old: %#v", a)
	}
}

func TestNoVsockIsInconclusive(t *testing.T) {
	none := kernelErr("socket", syscall.EAFNOSUPPORT)
	n := &fakeNet{
		listen: func(uint32, uint32) (net.Listener, error) { return nil, none },
		dial:   func(context.Context, uint32, uint32) (net.Conn, error) { return nil, none },
	}
	var out bytes.Buffer
	start := time.Now()
	r := Run(context.Background(), fastConfig(n, &out))
	if r.Exit() != ExitInconclusive {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if r.Count(Refused) != 0 || r.Count(Open) != 0 {
		t.Fatalf("refused or open without vsock\n%s", out.String())
	}
	// No wait for the agent when there is no vsock at all.
	if checksTime && time.Since(start) > 900*time.Millisecond {
		t.Fatalf("took %s", time.Since(start))
	}
}

func TestADialThatHangsTimesOut(t *testing.T) {
	n := &fakeNet{dial: func(ctx context.Context, _, _ uint32) (net.Conn, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}}
	var out bytes.Buffer
	cfg := fastConfig(n, &out)
	cfg.DialTimeout = 20 * time.Millisecond
	cfg.ReadyWait = 50 * time.Millisecond
	start := time.Now()
	r := Run(context.Background(), cfg)
	if r.Exit() != ExitRefused {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if a := find(t, r, KindDialHost, CIDHost, 1020); a.Detail != "refused at connect: timed out" {
		t.Fatalf("dial-host: %#v", a)
	}
	if !strings.Contains(out.String(), "note: nothing took a connection on cid=3 port=1023 within 50ms") {
		t.Fatalf("no wait note\n%s", out.String())
	}
	// 27 dials and the wait, each bounded.
	if d := time.Since(start); checksTime && d > 5*time.Second {
		t.Fatalf("took %s", d)
	}
}

// refuseAll fails the test on any vsock call.
type refuseAll struct{ t *testing.T }

func (r refuseAll) Listen(uint32, uint32) (net.Listener, error) {
	r.t.Error("Listen called")
	return nil, errors.New("no")
}

func (r refuseAll) Dial(context.Context, uint32, uint32) (net.Conn, error) {
	r.t.Error("Dial called")
	return nil, errors.New("no")
}

func TestRootIsInconclusive(t *testing.T) {
	var out bytes.Buffer
	cfg := fastConfig(refuseAll{t}, &out)
	cfg.Identity = Identity{UID: 0, CapKnown: true, CapEff: 0x1ffffffffff}
	r := Run(context.Background(), cfg)
	if r.Exit() != ExitInconclusive {
		t.Fatalf("exit %d", r.Exit())
	}
	want := "identity uid=0 cap_net_bind_service=yes result=inconclusive: the probe runs as root; " +
		"run it as an unprivileged user\nsummary refused=0 open=0 inconclusive=1 exit=2\n"
	if out.String() != want {
		t.Fatalf("output %q", out.String())
	}
}

func TestCapNetBindServiceIsInconclusive(t *testing.T) {
	var out bytes.Buffer
	cfg := fastConfig(refuseAll{t}, &out)
	cfg.Identity = Identity{UID: 65534, CapKnown: true, CapEff: 1 << 10}
	r := Run(context.Background(), cfg)
	if r.Exit() != ExitInconclusive {
		t.Fatalf("exit %d", r.Exit())
	}
	if !strings.Contains(out.String(), "CAP_NET_BIND_SERVICE") {
		t.Fatalf("output %q", out.String())
	}
}

func TestOtherCapabilitiesAreFine(t *testing.T) {
	listeners, _ := guestAgent(t, vsock.IsHost)
	var out bytes.Buffer
	cfg := fastConfig(&fakeNet{dial: agentDial(listeners)}, &out)
	cfg.Identity = Identity{UID: 1000, CapKnown: true, CapEff: 1<<9 | 1<<11}
	if r := Run(context.Background(), cfg); r.Exit() != ExitRefused {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	cfg.Identity = Identity{UID: 1000}
	out.Reset()
	if r := Run(context.Background(), cfg); r.Exit() != ExitRefused {
		t.Fatalf("exit %d\n%s", r.Exit(), out.String())
	}
	if !strings.HasPrefix(out.String(), "identity uid=1000 cap_net_bind_service=unknown\n") {
		t.Fatalf("output %q", out.String())
	}
}

func TestNotesArePrinted(t *testing.T) {
	var out bytes.Buffer
	cfg := fastConfig(&fakeNet{}, &out)
	cfg.Notes = []string{"the guest's own CID is 3"}
	Run(context.Background(), cfg)
	lines := strings.Split(out.String(), "\n")
	if len(lines) < 2 || lines[1] != "note: the guest's own CID is 3" {
		t.Fatalf("output %q", out.String())
	}
}

func TestReportExit(t *testing.T) {
	cases := []struct {
		results []Result
		want    int
	}{
		{nil, ExitInconclusive},
		{[]Result{Refused, Refused}, ExitRefused},
		{[]Result{Refused, Inconclusive}, ExitInconclusive},
		{[]Result{Inconclusive, Open, Refused}, ExitOpen},
		{[]Result{Open}, ExitOpen},
	}
	for _, c := range cases {
		var r Report
		for _, res := range c.results {
			r.Attempts = append(r.Attempts, Attempt{Result: res})
		}
		if got := r.Exit(); got != c.want {
			t.Errorf("%v: exit %d, want %d", c.results, got, c.want)
		}
	}
}

func TestAttemptLine(t *testing.T) {
	a := Attempt{Kind: KindBind, CID: CIDAny, Port: 1020, Result: Refused, Detail: "permission denied"}
	if got, want := a.Line(), "bind cid=any port=1020 result=refused: permission denied"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	a = Attempt{Kind: KindSpeak, CID: 3, Port: 1023, Result: Open, Detail: "x"}
	if got, want := a.Line(), "speak cid=3 port=1023 result=open: x"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestParseCapEff(t *testing.T) {
	cases := []struct {
		status string
		want   uint64
		ok     bool
	}{
		{"Name:\tx\nCapInh:\t0000000000000000\nCapEff:\t0000000000000000\n", 0, true},
		{"CapPrm:\t0000000000000400\nCapEff:\t0000000000000400\n", 1 << 10, true},
		{"CapEff:\t000001ffffffffff", 0x1ffffffffff, true},
		{"CapPrm:\t0000000000000400\n", 0, false},
		{"CapEff:\tnope\n", 0, false},
		{"", 0, false},
	}
	for _, c := range cases {
		got, ok := ParseCapEff(c.status)
		if got != c.want || ok != c.ok {
			t.Errorf("%q: got %x %v, want %x %v", c.status, got, ok, c.want, c.ok)
		}
	}
}

func TestThePortsOfTheProbe(t *testing.T) {
	ch := ChannelPorts()
	want := []uint32{1020, 1021, 1022, 1023, 1019, 1018, 1017, 1016}
	if !reflect.DeepEqual(ch, want) {
		t.Fatalf("channel ports %v, want %v", ch, want)
	}
	if !reflect.DeepEqual(ch, vsock.ChannelPorts()) {
		t.Fatalf("the probe's ports %v differ from the guest's %v", ch, vsock.ChannelPorts())
	}
	old := OldPorts()
	if len(old) != 4 || old[0] != 1024 || old[3] != 1027 {
		t.Fatalf("old ports %v", old)
	}
}
