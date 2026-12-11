package run

import (
	"bufio"
	"context"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// accessRunner opens an access socket with the forwarding function f.
func accessRunner(t *testing.T, cfg Config, f func(context.Context, proto.AccessRequest) bool) (*Runner, string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avr")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "d", "a.sock")
	cfg.AccessSocket = path
	cfg.Log = func(string, ...any) {}
	r := New(cfg)
	if f != nil {
		r.OnAccessRequest(func(ctx context.Context, req proto.AccessRequest) (bool, string) { return f(ctx, req), "" })
	}
	r.openAccessRequests(os.Getuid(), os.Getgid())
	t.Cleanup(r.closeAccessRequests)
	if r.access == nil {
		t.Fatal("the access socket was not opened")
	}
	return r, path
}

func dialAccess(t *testing.T, path string) net.Conn {
	t.Helper()
	conn, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	return conn
}

// askAccess writes data and returns all the listener answered before it
// closed the connection.
func askAccess(t *testing.T, path string, data []byte) string {
	t.Helper()
	conn := dialAccess(t, path)
	// A write may fail when the listener closes first (over size).
	_, _ = conn.Write(data)
	got, _ := io.ReadAll(conn)
	return string(got)
}

func TestAccessRequestRoundTrip(t *testing.T) {
	seen := make(chan proto.AccessRequest, 1)
	_, path := accessRunner(t, Config{}, func(_ context.Context, req proto.AccessRequest) bool {
		seen <- req
		return true
	})
	got := askAccess(t, path, []byte(`{"kind":"host","target":"example.com","port":443,"reason":"docs\nplease"}`+"\n"))
	if got != "allowed\n" {
		t.Fatalf("answer %q", got)
	}
	req := <-seen
	if req.Kind != "host" || req.Target != "example.com" || req.Port != 443 || req.Reason != "docs please" {
		t.Fatalf("forwarded %+v", req)
	}
	if len(req.ID) != 32 || req.Validate() != nil {
		t.Fatalf("id %q: %v", req.ID, req.Validate())
	}
	denying, path2 := accessRunner(t, Config{}, func(context.Context, proto.AccessRequest) bool { return false })
	_ = denying
	if got := askAccess(t, path2, []byte(`{"kind":"host","target":"example.com"}`+"\n")); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
}

// Negative: only the agent's user (and root) may connect. The socket is mode
// 0600 and owned by the user the test runs as, and no other file is left in
// its folder (the private folder it was bound in is gone).
func TestAccessSocketOnlyForTheAgentsUser(t *testing.T) {
	_, path := accessRunner(t, Config{}, nil)
	info, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", info.Mode())
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || int(st.Uid) != os.Getuid() {
		t.Fatalf("owner %v", info.Sys())
	}
	entries, err := os.ReadDir(filepath.Dir(path))
	if err != nil || len(entries) != 1 {
		t.Fatalf("folder holds %v, %v", entries, err)
	}
}

// Negative: a stale file, or a link, at the path is replaced by the socket;
// the link's target is left alone. A folder path that is a link is refused.
func TestAccessSocketReplacesAStaleFileAndRefusesALinkedFolder(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "avr")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(dir) }()
	victim := filepath.Join(dir, "victim")
	if err := os.WriteFile(victim, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "a.sock")
	if err := os.Symlink(victim, path); err != nil {
		t.Fatal(err)
	}
	ln, err := listenAccessSocket(path, os.Getuid(), os.Getgid())
	if err != nil {
		t.Fatal(err)
	}
	_ = ln.Close()
	if info, err := os.Lstat(path); err != nil || info.Mode()&os.ModeSocket == 0 {
		t.Fatalf("path is %v, %v", info, err)
	}
	if data, err := os.ReadFile(victim); err != nil || string(data) != "keep" {
		t.Fatalf("victim %q, %v", data, err)
	}
	linked := filepath.Join(dir, "linked")
	if err := os.Symlink(dir, linked); err != nil {
		t.Fatal(err)
	}
	if _, err := listenAccessSocket(filepath.Join(linked, "a.sock"), os.Getuid(), os.Getgid()); err == nil {
		t.Fatal("a linked folder was taken")
	}
}

// Negative: a line over proto.AccessInputBytes is closed with no answer and
// nothing forwarded; a line of exactly the bound is taken.
func TestAccessRequestOverSizeClosesWithoutAFrame(t *testing.T) {
	var calls atomic.Int32
	_, path := accessRunner(t, Config{}, func(context.Context, proto.AccessRequest) bool {
		calls.Add(1)
		return true
	})
	pad := func(n int) []byte {
		head := `{"kind":"host","target":"example.com","reason":"`
		return []byte(head + strings.Repeat("a", n-len(head)-2) + `"}`)
	}
	over := append(pad(proto.AccessInputBytes+1), '\n')
	if got := askAccess(t, path, over); got != "" {
		t.Fatalf("over size answered %q", got)
	}
	if got := askAccess(t, path, append(pad(10_000), '\n')); got != "" {
		t.Fatalf("far over size answered %q", got)
	}
	if calls.Load() != 0 {
		t.Fatalf("%d requests forwarded", calls.Load())
	}
	if got := askAccess(t, path, append(pad(proto.AccessInputBytes), '\n')); got != "allowed\n" {
		t.Fatalf("a line of the bound answered %q", got)
	}
}

// Negative: a line the listener refuses is answered "denied" and never
// forwarded: malformed JSON, an unknown kind, a target with a NUL, a line
// break or another control character, an unknown member, a duplicate member,
// a port out of range, a missing target, not an object.
func TestAccessRequestBadLinesAreDeniedWithoutAFrame(t *testing.T) {
	var calls atomic.Int32
	_, path := accessRunner(t, Config{}, func(context.Context, proto.AccessRequest) bool {
		calls.Add(1)
		return true
	})
	for _, line := range []string{
		`{"kind":"host","target":"example.com"`,
		`not json`,
		`{"kind":"anything","target":"example.com"}`,
		`{"kind":"Host","target":"example.com"}`,
		`{"kind":"host","target":"exa\u0000mple.com"}`,
		`{"kind":"host","target":"example.com\nevil.com"}`,
		`{"kind":"host","target":"example.com\r"}`,
		`{"kind":"host","target":"exa\u0085mple.com"}`,
		`{"kind":"host","target":""}`,
		`{"kind":"host"}`,
		`{"kind":"host","target":"example.com","allowed":true}`,
		`{"kind":"host","target":"a.com","target":"b.com"}`,
		`{"kind":"host","target":"example.com","port":70000}`,
		`{"kind":"host","target":"example.com","port":-1}`,
		`{"kind":"host","target":"example.com","port":"443"}`,
		`["host","example.com"]`,
		"{\"kind\":\"host\",\"target\":\"\xff\"}",
	} {
		if got := askAccess(t, path, []byte(line+"\n")); got != "denied\n" {
			t.Errorf("%s answered %q", line, got)
		}
	}
	if calls.Load() != 0 {
		t.Fatalf("%d requests forwarded", calls.Load())
	}
}

// Negative: a connection that writes no line in time, or ends without a line
// feed, is closed with no answer.
func TestAccessRequestWithoutALineIsClosed(t *testing.T) {
	_, path := accessRunner(t, Config{AccessReadWait: 50 * time.Millisecond}, func(context.Context, proto.AccessRequest) bool {
		return true
	})
	conn := dialAccess(t, path)
	got, _ := io.ReadAll(conn)
	if len(got) != 0 {
		t.Fatalf("silence answered %q", got)
	}
	conn = dialAccess(t, path)
	_, _ = conn.Write([]byte(`{"kind":"host","target":"example.com"}`))
	_ = conn.(*net.UnixConn).CloseWrite()
	if got, _ := io.ReadAll(conn); len(got) != 0 {
		t.Fatalf("a line without a line feed answered %q", got)
	}
}

// Negative: at most four connections are served at once; a fifth waits until
// one ends.
func TestAccessRequestFifthConnectionWaits(t *testing.T) {
	release := make(chan struct{})
	var started atomic.Int32
	_, path := accessRunner(t, Config{}, func(ctx context.Context, _ proto.AccessRequest) bool {
		started.Add(1)
		select {
		case <-release:
			return true
		case <-ctx.Done():
			return false
		}
	})
	line := []byte(`{"kind":"host","target":"example.com"}` + "\n")
	var held []net.Conn
	for range AccessConnections {
		c := dialAccess(t, path)
		if _, err := c.Write(line); err != nil {
			t.Fatal(err)
		}
		held = append(held, c)
	}
	waitFor(t, func() bool { return started.Load() == AccessConnections })
	fifth := dialAccess(t, path)
	if _, err := fifth.Write(line); err != nil {
		t.Fatal(err)
	}
	// Not a wall-clock bound on the code: the fifth must not be served
	// while the four are held, so any pause shows a fault.
	time.Sleep(100 * time.Millisecond)
	if n := started.Load(); n != AccessConnections {
		t.Fatalf("%d requests served at once", n)
	}
	close(release)
	if got, _ := bufio.NewReader(fifth).ReadString('\n'); got != "allowed\n" {
		t.Fatalf("fifth answered %q", got)
	}
	for _, c := range held {
		if got, _ := bufio.NewReader(c).ReadString('\n'); got != "allowed\n" {
			t.Fatalf("held answered %q", got)
		}
	}
}

// Negative: no answer within the wait is "denied"; the forwarding function
// sees its context end. The wait is shortened here.
func TestAccessRequestNoAnswerIsDenied(t *testing.T) {
	ended := make(chan struct{})
	_, path := accessRunner(t, Config{AccessWait: 50 * time.Millisecond}, func(ctx context.Context, _ proto.AccessRequest) bool {
		<-ctx.Done()
		close(ended)
		return false
	})
	if got := askAccess(t, path, []byte(`{"kind":"host","target":"example.com"}`+"\n")); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	<-ended
}

// Closing ends a wait in progress, removes the socket, and a request with no
// forwarding function set is denied.
func TestAccessRequestsCloseEndsWaitsAndRemovesTheSocket(t *testing.T) {
	waiting := make(chan struct{})
	r, path := accessRunner(t, Config{}, func(ctx context.Context, _ proto.AccessRequest) bool {
		close(waiting)
		<-ctx.Done()
		return true
	})
	conn := dialAccess(t, path)
	_, _ = conn.Write([]byte(`{"kind":"host","target":"example.com"}` + "\n"))
	<-waiting
	r.closeAccessRequests()
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		t.Fatalf("socket left: %v", err)
	}
	_, path2 := accessRunner(t, Config{}, nil)
	if got := askAccess(t, path2, []byte(`{"kind":"host","target":"example.com"}`+"\n")); got != "denied\n" {
		t.Fatalf("answer without a function %q", got)
	}
}

func TestAccessRequestsWithoutPathOpenNothing(t *testing.T) {
	r := New(Config{Log: func(string, ...any) {}})
	r.openAccessRequests(os.Getuid(), os.Getgid())
	if r.access != nil {
		t.Fatal("opened without a path")
	}
	r.closeAccessRequests()
}
