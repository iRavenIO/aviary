package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/insomniacslk/dhcp/dhcpv4"
	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/handoff"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// lockedBuffer is a bytes.Buffer that two loggers may write at once.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// lines decodes every line as one JSON object, failing on any other line.
func (b *lockedBuffer) lines(t *testing.T) []map[string]any {
	t.Helper()
	var out []map[string]any
	sc := bufio.NewScanner(strings.NewReader(b.String()))
	for sc.Scan() {
		var m map[string]any
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			t.Errorf("stderr line is not one JSON object: %q", sc.Text())
			continue
		}
		out = append(out, m)
	}
	return out
}

// socketPair returns two raw descriptors. The caller owns both.
func socketPair(t *testing.T, kind int) (int, int) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, kind, 0)
	if err != nil {
		t.Fatal(err)
	}
	return fds[0], fds[1]
}

// conn turns a raw descriptor into a connection the test closes.
func conn(t *testing.T, fd int) net.Conn {
	t.Helper()
	f := os.NewFile(uintptr(fd), "test")
	c, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	return c
}

func TestVersion(t *testing.T) {
	var stdout, stderr lockedBuffer
	if code := run(context.Background(), []string{"--version"}, &stdout, &stderr); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	if got, want := stdout.String(), "av-netstack 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func fdArgs(vm, proxy, control, record int) []string {
	return []string{
		"--vm-fd", strconv.Itoa(vm), "--proxy-fd", strconv.Itoa(proxy),
		"--control-fd", strconv.Itoa(control), "--record-fd", strconv.Itoa(record),
		"--mac", netstacktest.GuestMAC,
	}
}

// TestRefusesBadArguments: descriptors below 3, the same descriptor twice,
// and descriptors of the wrong kind are refused before anything runs. A
// refused descriptor is left open, so the test leaks a few on purpose
// rather than close a number run may already have closed.
func TestRefusesBadArguments(t *testing.T) {
	file, err := os.CreateTemp(t.TempDir(), "plain")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = file.Close() }()
	dup := func() int {
		fd, err := syscall.Dup(int(file.Fd()))
		if err != nil {
			t.Fatal(err)
		}
		return fd
	}
	// Each case gets fresh descriptors: a case that fails late has already
	// taken, and closed, the good ones before the bad one.
	fresh := func() (int, int, int, int, int) {
		vm, _ := socketPair(t, syscall.SOCK_DGRAM)
		px, _ := socketPair(t, syscall.SOCK_STREAM)
		ctl, _ := socketPair(t, syscall.SOCK_STREAM)
		rec, _ := socketPair(t, syscall.SOCK_STREAM)
		dgram, _ := socketPair(t, syscall.SOCK_DGRAM)
		return vm, px, ctl, rec, dgram
	}
	for name, tc := range map[string]struct {
		args func(vm, px, ctl, rec, dgram int) []string
		code int
	}{
		"stdin as the VM": {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(0, px, ctl, rec) }, 2},
		"a missing descriptor": {func(vm, px, ctl, rec, dgram int) []string {
			return []string{"--vm-fd", strconv.Itoa(vm), "--mac", netstacktest.GuestMAC}
		}, 2},
		"the same descriptor": {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(vm, px, px, rec) }, 2},
		"extra argument":      {func(vm, px, ctl, rec, dgram int) []string { return append(fdArgs(vm, px, ctl, rec), "extra") }, 2},
		"unknown flag":        {func(vm, px, ctl, rec, dgram int) []string { return []string{"--no-such-flag"} }, 2},
		"the old flag": {func(vm, px, ctl, rec, dgram int) []string {
			return []string{"--fd", "3", "--mac", netstacktest.GuestMAC}
		}, 2},
		"VM is a file":         {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(dup(), px, ctl, rec) }, 1},
		"VM is a stream":       {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(px, vm, ctl, rec) }, 1},
		"proxy is a datagram":  {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(vm, dgram, ctl, rec) }, 1},
		"proxy is a file":      {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(vm, dup(), ctl, rec) }, 1},
		"control is a file":    {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(vm, px, dup(), rec) }, 1},
		"record is a datagram": {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(vm, px, ctl, dgram) }, 1},
		"control is not open":  {func(vm, px, ctl, rec, dgram int) []string { return fdArgs(vm, px, 999, rec) }, 1},
	} {
		var stdout, stderr lockedBuffer
		if code := run(context.Background(), tc.args(fresh()), &stdout, &stderr); code != tc.code {
			t.Errorf("%s: exit code %d, want %d (%s)", name, code, tc.code, stderr.String())
		}
	}
}

// started is av-netstack running in process, as aviaryd would start it.
type started struct {
	guest   net.Conn
	proxy   *net.UnixConn
	control *wire.Writer
	ctlConn net.Conn
	records *wire.Reader
	recConn net.Conn
	stderr  *lockedBuffer
	cancel  context.CancelCauseFunc
	done    chan int
}

func startNetstack(t *testing.T) *started {
	t.Helper()
	vmHost, vmGuest := socketPair(t, syscall.SOCK_DGRAM)
	pxHost, pxPeer := socketPair(t, syscall.SOCK_STREAM)
	ctlHost, ctlPeer := socketPair(t, syscall.SOCK_STREAM)
	recHost, recPeer := socketPair(t, syscall.SOCK_STREAM)
	ctx, cancel := context.WithCancelCause(context.Background())
	s := &started{
		guest: conn(t, vmGuest), proxy: conn(t, pxPeer).(*net.UnixConn),
		ctlConn: conn(t, ctlPeer), recConn: conn(t, recPeer),
		stderr: &lockedBuffer{}, cancel: cancel, done: make(chan int, 1),
	}
	s.control = wire.NewWriter(s.ctlConn)
	s.records = wire.NewReader(s.recConn)
	go func() {
		var stdout lockedBuffer
		s.done <- run(ctx, fdArgs(vmHost, pxHost, ctlHost, recHost), &stdout, s.stderr)
	}()
	t.Cleanup(func() { s.wait(t) })
	return s
}

func (s *started) send(t *testing.T, m wire.Message) {
	t.Helper()
	if err := wire.WriteMessage(s.control, m); err != nil {
		t.Fatal(err)
	}
}

func startMessage() wire.Start {
	return wire.Start{Mode: "allowlist", Names: []string{}, Policy: wire.Policy{Rules: []wire.Rule{}, Deny: []string{}, AllowPrivate: []string{}}}
}

// wait returns the exit status, cancelling the run if it has not ended in
// 5 s.
func (s *started) wait(t *testing.T) int {
	t.Helper()
	select {
	case code := <-s.done:
		s.done <- code
		return code
	case <-time.After(5 * time.Second):
		s.cancel(nil)
		t.Fatal("av-netstack did not stop within 5 s")
		return -1
	}
}

func (s *started) waitReady(t *testing.T) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(s.stderr.String(), `"msg":"ready"`) {
		if time.Now().After(deadline) {
			t.Fatalf("no ready line in %s", s.stderr.String())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// readRecords reads records until the channel closes.
func (s *started) readRecords(t *testing.T) []wire.Message {
	t.Helper()
	_ = s.recConn.SetReadDeadline(time.Now().Add(10 * time.Second))
	var out []wire.Message
	for {
		m, err := wire.ReadMessage(s.records, wire.RecordChannel)
		if err != nil {
			if !errors.Is(err, io.EOF) {
				t.Errorf("record channel: %v", err)
			}
			return out
		}
		out = append(out, m)
	}
}

// TestFullRun: start, DHCP, DNS, a stream handed to av-proxy with its name,
// a blocked stream, then stop: status 0, with the records and the last drop
// counters on the record channel.
func TestFullRun(t *testing.T) {
	s := startNetstack(t)
	s.send(t, startMessage())
	s.waitReady(t)

	mac, _ := net.ParseMAC(netstacktest.GuestMAC)
	m, err := dhcpv4.NewDiscovery(mac)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.guest.Write(netstacktest.DHCPFrame(mac, m)); err != nil {
		t.Fatal(err)
	}
	offer, err := netstacktest.ReadDHCP(s.guest, 5*time.Second)
	if err != nil || offer.YourIPAddr.String() != netstack.GuestIP {
		t.Fatalf("offer %v, %v", offer, err)
	}

	g := netstacktest.NewGuest(t, s.guest)
	q := new(dns.Msg)
	q.SetQuestion("api.example.com.", dns.TypeA)
	qb, _ := q.Pack()
	rb, err := g.ExchangeUDP("8.8.8.8:53", qb, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	var r dns.Msg
	if err := r.Unpack(rb); err != nil || len(r.Answer) != 1 {
		t.Fatalf("DNS reply %v, %v", r.Answer, err)
	}
	addr := r.Answer[0].(*dns.A).A.String()

	// av-proxy's side: take the stream and echo it.
	got := make(chan handoff.Header, 1)
	go func() {
		h, f, err := handoff.Receive(s.proxy)
		if err != nil {
			t.Error(err)
			return
		}
		got <- h
		c, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Error(err)
			return
		}
		defer func() { _ = c.Close() }()
		_, _ = io.Copy(c, c)
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := g.DialTCP(ctx, addr+":443")
	if err != nil {
		t.Fatal(err)
	}
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 5)
	if _, err := io.ReadFull(c, buf); err != nil || string(buf) != "hello" {
		t.Fatalf("echo %q, %v", buf, err)
	}
	_ = c.Close()
	if h := <-got; h.Name != "api.example.com" || h.Addr.String() != addr || h.Port != 443 {
		t.Fatalf("header %+v", h)
	}
	ctx2, cancel2 := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel2()
	if c, err := g.DialTCP(ctx2, "203.0.113.10:22"); err == nil {
		_ = c.Close()
		t.Fatal("SSH to a direct address was let through")
	}

	s.send(t, wire.Stop{Reason: "test"})
	recs := s.readRecords(t)
	if code := s.wait(t); code != 0 {
		t.Fatalf("exit code %d after stop: %s", code, s.stderr.String())
	}
	var dnsSeen, blocked, counters bool
	for _, m := range recs {
		switch v := m.(type) {
		case wire.Connection:
			dnsSeen = dnsSeen || (v.Protocol == "dns" && v.Name == "api.example.com")
			blocked = blocked || (v.Port == 22 && v.Reason == netstack.ReasonProtocolNotSupported)
		case wire.DropCounters:
			counters = true
		}
	}
	if !dnsSeen || !blocked || !counters {
		t.Fatalf("dns %v, blocked %v, drop counters %v in %d records", dnsSeen, blocked, counters, len(recs))
	}
	if _, ok := recs[len(recs)-1].(wire.DropCounters); !ok {
		t.Error("the last record is not the run's drop counters")
	}
	_ = s.stderr.lines(t)
}

// TestControlChannelMisuse: anything but start first, a second start, a
// malformed frame and a closed channel each end the run with status 1.
func TestControlChannelMisuse(t *testing.T) {
	garbage := func(t *testing.T, s *started) {
		frame := binary.BigEndian.AppendUint32(nil, 3)
		if _, err := s.ctlConn.Write(append(frame, "{x}"...)); err != nil {
			t.Fatal(err)
		}
	}
	oversized := func(t *testing.T, s *started) {
		if _, err := s.ctlConn.Write(binary.BigEndian.AppendUint32(nil, 1<<30)); err != nil {
			t.Fatal(err)
		}
	}
	for name, steps := range map[string][]func(*testing.T, *started){
		"stop first":              {func(t *testing.T, s *started) { s.send(t, wire.Stop{}) }},
		"garbage first":           {garbage},
		"oversized first":         {oversized},
		"closed before start":     {func(t *testing.T, s *started) { _ = s.ctlConn.Close() }},
		"second start":            {func(t *testing.T, s *started) { s.send(t, startMessage()) }, func(t *testing.T, s *started) { s.waitReady(t); s.send(t, startMessage()) }},
		"remove-rule after start": {func(t *testing.T, s *started) { s.send(t, startMessage()) }, func(t *testing.T, s *started) { s.waitReady(t); s.send(t, wire.RemoveRule{ID: "docs"}) }},
		"allow-rule after start": {func(t *testing.T, s *started) { s.send(t, startMessage()) }, func(t *testing.T, s *started) {
			s.waitReady(t)
			s.send(t, wire.AllowRule{Rule: wire.Rule{ID: "x", Protocol: "http", Host: "a.example", MaxRequestBytes: 1}})
		}},
		"garbage after start": {func(t *testing.T, s *started) { s.send(t, startMessage()) }, func(t *testing.T, s *started) { s.waitReady(t); garbage(t, s) }},
		"closed after start":  {func(t *testing.T, s *started) { s.send(t, startMessage()) }, func(t *testing.T, s *started) { s.waitReady(t); _ = s.ctlConn.Close() }},
	} {
		t.Run(name, func(t *testing.T) {
			s := startNetstack(t)
			for _, step := range steps {
				step(t, s)
			}
			if code := s.wait(t); code != 1 {
				t.Fatalf("exit code %d, want 1", code)
			}
		})
	}
}

// set-mode is taken and ignored: av-netstack does not enforce the mode. The
// run goes on, a stop still ends it cleanly, and a bad one still ends it.
func TestSetModeIsTakenAndIgnored(t *testing.T) {
	s := startNetstack(t)
	s.send(t, startMessage())
	s.waitReady(t)
	s.send(t, wire.SetMode{Mode: wire.ModeOpen})
	s.send(t, wire.SetMode{Mode: wire.ModeAllowlist})
	s.send(t, wire.Stop{})
	if code := s.wait(t); code != 0 {
		t.Fatalf("exit code %d, want 0", code)
	}
}

func TestBadSetModeEndsTheRun(t *testing.T) {
	s := startNetstack(t)
	s.send(t, startMessage())
	s.waitReady(t)
	payload := []byte(`{"version":1,"type":"set-mode","body":{"mode":"closed"}}`)
	if _, err := s.ctlConn.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(payload))), payload...)); err != nil {
		t.Fatal(err)
	}
	if code := s.wait(t); code != 1 {
		t.Fatalf("exit code %d, want 1", code)
	}
}

func TestStartWithBadAllowPrivateIsRefused(t *testing.T) {
	s := startNetstack(t)
	// The wire refuses to encode it, so write the frame by hand.
	payload := []byte(`{"version":1,"type":"start","body":{"mode":"allowlist","names":[],"policy":{"rules":[],"deny":[],"allowPrivate":["8.8.8.0/24"]}}}`)
	if _, err := s.ctlConn.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(payload))), payload...)); err != nil {
		t.Fatal(err)
	}
	if code := s.wait(t); code != 1 {
		t.Fatalf("exit code %d, want 1", code)
	}
}

// TestRecordChannelFailureEndsTheRun: aviaryd must see what the VM does, so
// a record channel that fails ends the run with status 1.
func TestRecordChannelFailureEndsTheRun(t *testing.T) {
	s := startNetstack(t)
	s.send(t, startMessage())
	s.waitReady(t)
	_ = s.recConn.Close()
	g := netstacktest.NewGuest(t, s.guest)
	q := new(dns.Msg)
	q.SetQuestion("a.example.com.", dns.TypeA)
	qb, _ := q.Pack()
	for i := 0; i < 5; i++ {
		_, _ = g.ExchangeUDP("8.8.8.8:53", qb, time.Second)
		select {
		case code := <-s.done:
			s.done <- code
			if code != 1 {
				t.Fatalf("exit code %d, want 1", code)
			}
			return
		default:
		}
	}
	if code := s.wait(t); code != 1 {
		t.Fatalf("exit code %d, want 1", code)
	}
}

func TestExitsWithAnErrorWhenAviarydHasGone(t *testing.T) {
	for name, afterStart := range map[string]bool{"before start": false, "after start": true} {
		t.Run(name, func(t *testing.T) {
			s := startNetstack(t)
			if afterStart {
				s.send(t, startMessage())
				s.waitReady(t)
			}
			s.cancel(errParentGone)
			if code := s.wait(t); code != 1 {
				t.Fatalf("exit code %d, want 1", code)
			}
			if !strings.Contains(s.stderr.String(), "has gone") {
				t.Fatalf("no reason in %s", s.stderr.String())
			}
		})
	}
}

func TestSignalStopsCleanly(t *testing.T) {
	s := startNetstack(t)
	s.send(t, startMessage())
	s.waitReady(t)
	s.cancel(nil)
	if code := s.wait(t); code != 0 {
		t.Fatalf("exit code %d, want 0", code)
	}
}

func TestWatchParentNoticesANewParent(t *testing.T) {
	var mu sync.Mutex
	parent := 4242
	getppid := func() int {
		mu.Lock()
		defer mu.Unlock()
		return parent
	}
	gone := make(chan struct{}, 2)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go watchParent(ctx, getppid, time.Millisecond, func() { gone <- struct{}{} })
	select {
	case <-gone:
		t.Fatal("gone before the parent changed")
	case <-time.After(50 * time.Millisecond):
	}
	mu.Lock()
	parent = 1
	mu.Unlock()
	select {
	case <-gone:
	case <-time.After(5 * time.Second):
		t.Fatal("a new parent was not noticed")
	}
}

func TestWatchParentNoticesAParentThatWasAlreadyGone(t *testing.T) {
	gone := make(chan struct{}, 1)
	watchParent(context.Background(), func() int { return 1 }, time.Hour, func() { gone <- struct{}{} })
	select {
	case <-gone:
	default:
		t.Fatal("a netstack started with launchd as its parent kept running")
	}
}

// TestGoneProxyChannelEndsTheRun: review B1-7. When av-proxy's end of the
// hand-off channel is gone, the next stream is reset and the run ends with
// status 1, so aviaryd sees it; it does not go on silently.
func TestGoneProxyChannelEndsTheRun(t *testing.T) {
	s := startNetstack(t)
	s.send(t, startMessage())
	s.waitReady(t)
	_ = s.proxy.Close()
	go func() { _, _ = io.Copy(io.Discard, s.recConn) }()
	g := netstacktest.NewGuest(t, s.guest)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if c, err := g.DialTCP(ctx, "203.0.113.10:443"); err == nil {
		_ = c.Close()
		t.Fatal("a stream was made with av-proxy gone")
	}
	if code := s.wait(t); code != 1 {
		t.Fatalf("exit code %d, want 1: %s", code, s.stderr.String())
	}
	if !strings.Contains(s.stderr.String(), "the channel to av-proxy is gone") {
		t.Errorf("no reason in the log: %s", s.stderr.String())
	}
}

// Task R1: av-netstack takes no set-credential frame, before or after start.
// The run ends with an error and the secret shows in no log line.
func TestSetCredentialEndsTheRun(t *testing.T) {
	const rotated = "ROTATEDMARK-4b8e21"
	for _, afterStart := range []bool{false, true} {
		s := startNetstack(t)
		if afterStart {
			s.send(t, startMessage())
			s.waitReady(t)
		}
		s.send(t, wire.SetCredential{Slot: "api", Secret: wire.NewSecret([]byte(rotated))})
		if code := s.wait(t); code != 1 {
			t.Fatalf("after start %v: exit code %d, want 1", afterStart, code)
		}
		if strings.Contains(s.stderr.String(), rotated) {
			t.Fatal("the secret of a set-credential frame is in the log")
		}
	}
}
