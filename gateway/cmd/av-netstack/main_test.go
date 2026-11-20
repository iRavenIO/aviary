package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net"
	"os"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/insomniacslk/dhcp/dhcpv4"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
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

func TestVersion(t *testing.T) {
	var stdout, stderr lockedBuffer
	if code := run(context.Background(), []string{"--version"}, &stdout, &stderr); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	if got, want := stdout.String(), "av-netstack 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestRefusesBadArguments(t *testing.T) {
	file, err := os.CreateTemp(t.TempDir(), "plain")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = file.Close() }()
	plain, err := syscall.Dup(int(file.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		args []string
		code int
	}{
		{[]string{"--fd", "2", "--mac", netstacktest.GuestMAC}, 2},
		{[]string{"--mac", netstacktest.GuestMAC, "extra"}, 2},
		{[]string{"--no-such-flag"}, 2},
		{[]string{"--fd", itoa(plain), "--mac", netstacktest.GuestMAC}, 1},
	} {
		var stdout, stderr lockedBuffer
		if code := run(context.Background(), tc.args, &stdout, &stderr); code != tc.code {
			t.Errorf("%v: exit code %d, want %d", tc.args, code, tc.code)
		}
	}
	_ = syscall.Close(plain)
}

func itoa(i int) string {
	b, _ := json.Marshal(i)
	return string(b)
}

// started is av-netstack running in process on one end of a socket pair.
type started struct {
	guest  net.Conn
	stderr *lockedBuffer
	cancel context.CancelFunc
	done   chan int
}

// startNetstack runs the command as aviaryd would start it, with the socket
// at a descriptor of its own and the guest's MAC address.
func startNetstack(t *testing.T) *started {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	guestFile := os.NewFile(uintptr(fds[1]), "guest")
	guest, err := net.FileConn(guestFile)
	_ = guestFile.Close()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	s := &started{guest: guest, stderr: &lockedBuffer{}, cancel: cancel, done: make(chan int, 1)}
	go func() {
		var stdout lockedBuffer
		s.done <- run(ctx, []string{"--fd", itoa(fds[0]), "--mac", netstacktest.GuestMAC}, &stdout, s.stderr)
	}()
	t.Cleanup(func() {
		s.stop(t)
		_ = guest.Close()
	})
	return s
}

func (s *started) stop(t *testing.T) int {
	t.Helper()
	s.cancel()
	select {
	case code := <-s.done:
		s.done <- code
		return code
	case <-time.After(5 * time.Second):
		t.Fatal("av-netstack did not stop within 5 s")
		return -1
	}
}

func TestServesDHCPAndStopsCleanly(t *testing.T) {
	s := startNetstack(t)
	mac, err := net.ParseMAC(netstacktest.GuestMAC)
	if err != nil {
		t.Fatal(err)
	}
	m, err := dhcpv4.NewDiscovery(mac)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.guest.Write(netstacktest.DHCPFrame(mac, m)); err != nil {
		t.Fatal(err)
	}
	offer, err := netstacktest.ReadDHCP(s.guest, 5*time.Second)
	if err != nil {
		t.Fatalf("no offer: %v", err)
	}
	if got := offer.YourIPAddr.String(); got != netstack.GuestIP {
		t.Fatalf("offered %s, want %s", got, netstack.GuestIP)
	}
	if code := s.stop(t); code != 0 {
		t.Fatalf("exit code %d after a stop, want 0", code)
	}
	var ready map[string]any
	for _, line := range s.stderr.lines(t) {
		if line["msg"] == "ready" {
			ready = line
		}
	}
	if ready == nil {
		t.Fatalf("no ready line in %s", s.stderr.String())
	}
	if ready["relay"] != relayBuilt {
		t.Fatalf("ready line says relay %v, want %v", ready["relay"], relayBuilt)
	}
}

func TestExitsWithAnErrorWhenAviarydHasGone(t *testing.T) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = syscall.Close(fds[1]) }()
	ctx, cancel := context.WithCancelCause(context.Background())
	var stdout, stderr lockedBuffer
	done := make(chan int, 1)
	go func() {
		done <- run(ctx, []string{"--fd", itoa(fds[0]), "--mac", netstacktest.GuestMAC}, &stdout, &stderr)
	}()
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(stderr.String(), `"msg":"ready"`) && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	cancel(errParentGone)
	select {
	case code := <-done:
		if code != 1 {
			t.Fatalf("exit code %d, want 1", code)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("av-netstack did not stop")
	}
	if !strings.Contains(stderr.String(), "has gone") {
		t.Fatalf("no reason in %s", stderr.String())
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
