package run

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// sshPath is a short socket path: a Unix socket's path has a small limit.
func sshPath(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avs")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return filepath.Join(dir, "d", "s.sock")
}

// sshRunner opens the agent socket with a fake host that takes each request from the
// channel. Every wait is long unless cfg sets it, so no test depends on speed.
func sshRunner(t *testing.T, cfg Config) (*Runner, string, chan proto.SSHAgentRequest) {
	t.Helper()
	cfg.SSHAgentSocket = sshPath(t)
	cfg.Log = func(string, ...any) {}
	r := New(cfg)
	seen := make(chan proto.SSHAgentRequest, 64)
	r.OnSSHAgentRequest(func(m proto.SSHAgentRequest) bool { seen <- m; return true })
	r.openSSHAgent(os.Getuid(), os.Getgid())
	t.Cleanup(r.closeSSHAgent)
	if r.sshAgent == nil {
		t.Fatal("the agent socket was not opened")
	}
	return r, cfg.SSHAgentSocket, seen
}

func framed(message ...byte) []byte {
	return append(binary.BigEndian.AppendUint32(nil, uint32(len(message))), message...)
}

func sendSSH(t *testing.T, conn net.Conn, message ...byte) {
	t.Helper()
	if _, err := conn.Write(framed(message...)); err != nil {
		t.Fatal(err)
	}
}

func readSSH(t *testing.T, conn net.Conn) []byte {
	t.Helper()
	var head [4]byte
	if _, err := io.ReadFull(conn, head[:]); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, binary.BigEndian.Uint32(head[:]))
	if _, err := io.ReadFull(conn, got); err != nil {
		t.Fatal(err)
	}
	return got
}

func next(t *testing.T, seen chan proto.SSHAgentRequest) proto.SSHAgentRequest {
	t.Helper()
	select {
	case m := <-seen:
		return m
	case <-time.After(30 * time.Second):
		t.Fatal("no request reached the host")
		return proto.SSHAgentRequest{}
	}
}

func wantSSH(t *testing.T, conn net.Conn, want ...byte) {
	t.Helper()
	if got := readSSH(t, conn); !bytes.Equal(got, want) {
		t.Fatalf("reply %v, want %v", got, want)
	}
}

func noRequest(t *testing.T, seen chan proto.SSHAgentRequest) {
	t.Helper()
	if len(seen) != 0 {
		t.Fatalf("a request reached the host: %+v", <-seen)
	}
}

// wantClosed reads until the guest closes the connection.
func wantClosed(t *testing.T, conn net.Conn) []byte {
	t.Helper()
	got, err := io.ReadAll(conn)
	if ne, ok := err.(net.Error); ok && ne.Timeout() {
		t.Fatal("the connection stayed open")
	}
	return got
}

func TestSSHAgentRoundTripAndSocketMode(t *testing.T) {
	r, path, seen := sshRunner(t, Config{})
	info, err := os.Lstat(path)
	if err != nil || info.Mode().Type() != os.ModeSocket || info.Mode().Perm() != 0o600 {
		t.Fatalf("socket %v %v", info, err)
	}
	conn := dialAccess(t, path)
	for _, c := range []struct{ send, answer []byte }{
		{[]byte{11}, []byte{12, 0, 0, 0, 0}},
		{[]byte{13, 1, 2, 3}, []byte{14, 9, 9}},
	} {
		sendSSH(t, conn, c.send...)
		m := next(t, seen)
		if !bytes.Equal(m.Message, c.send) || m.Validate() != nil {
			t.Fatalf("request %+v", m)
		}
		r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID, Message: c.answer})
		wantSSH(t, conn, c.answer...)
	}
}

func TestSSHAgentOtherTypesNeverReachTheHost(t *testing.T) {
	_, path, seen := sshRunner(t, Config{})
	conn := dialAccess(t, path)
	for _, typ := range []byte{0, 1, 5, 12, 14, 17, 18, 19, 22, 23, 25, 27, 255} {
		sendSSH(t, conn, typ, 1, 2)
		wantSSH(t, conn, 5)
	}
	noRequest(t, seen)
}

func TestSSHAgentBadLengths(t *testing.T) {
	_, path, seen := sshRunner(t, Config{SSHAgentReadWait: 100 * time.Millisecond})
	for name, data := range map[string][]byte{
		"zero":     {0, 0, 0, 0, 11},
		"too long": binary.BigEndian.AppendUint32(nil, proto.SSHAgentBytes+1),
		"huge":     {0xFF, 0xFF, 0xFF, 0xFF},
		"short":    {0, 0, 0, 10, 13},
		"half":     {0, 0},
	} {
		conn := dialAccess(t, path)
		if _, err := conn.Write(data); err != nil {
			t.Fatal(err)
		}
		got := wantClosed(t, conn)
		if len(got) != 0 && !bytes.Equal(got, framed(5)) {
			t.Fatalf("%s: got %v", name, got)
		}
	}
	noRequest(t, seen)
}

func TestSSHAgentLongestMessageIsForwarded(t *testing.T) {
	r, path, seen := sshRunner(t, Config{})
	conn := dialAccess(t, path)
	message := make([]byte, proto.SSHAgentBytes)
	message[0] = 13
	sendSSH(t, conn, message...)
	m := next(t, seen)
	if len(m.Message) != proto.SSHAgentBytes {
		t.Fatalf("length %d", len(m.Message))
	}
	if _, err := proto.MarshalFrame(m); err != nil {
		t.Fatalf("the longest request does not fit a frame: %v", err)
	}
	r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID})
	wantSSH(t, conn, 5)
}

func TestSSHAgentFifthRequestInFlightFails(t *testing.T) {
	r, path, seen := sshRunner(t, Config{})
	var conns []net.Conn
	var ids []int64
	for range SSHAgentRequests {
		conn := dialAccess(t, path)
		sendSSH(t, conn, 13)
		conns, ids = append(conns, conn), append(ids, next(t, seen).ID)
	}
	slices.Sort(ids)
	if len(slices.Compact(ids)) != SSHAgentRequests {
		t.Fatalf("ids %v", ids)
	}
	fifth := dialAccess(t, path)
	sendSSH(t, fifth, 13)
	wantSSH(t, fifth, 5)
	noRequest(t, seen)
	for _, id := range ids {
		r.SSHAgentReply(proto.SSHAgentReply{ID: id})
	}
	for _, c := range conns {
		wantSSH(t, c, 5)
	}
}

func TestSSHAgentUnknownDoubleAndWrongReplies(t *testing.T) {
	r, path, seen := sshRunner(t, Config{})
	conn := dialAccess(t, path)
	sendSSH(t, conn, 11)
	m := next(t, seen)
	r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID + 100, Message: []byte{12, 66}})
	r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID, Message: []byte{12, 1}})
	r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID, Message: []byte{12, 2}})
	wantSSH(t, conn, 12, 1)
	// Neither the unknown nor the second reply stays for the next request.
	for _, c := range []struct {
		send  byte
		reply []byte
	}{{11, []byte{14, 1}}, {13, []byte{12, 1}}, {13, []byte{6}}, {11, []byte{5, 1}}, {13, nil}} {
		sendSSH(t, conn, c.send)
		m := next(t, seen)
		r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID, Message: c.reply})
		wantSSH(t, conn, 5)
	}
}

func TestSSHAgentWaitEndsAndALateReplyIsIgnored(t *testing.T) {
	r, path, seen := sshRunner(t, Config{SSHAgentWait: 50 * time.Millisecond})
	conn := dialAccess(t, path)
	sendSSH(t, conn, 13)
	m := next(t, seen)
	wantSSH(t, conn, 5)
	r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID, Message: []byte{14}})
	sendSSH(t, conn, 1)
	wantSSH(t, conn, 5)
}

func TestSSHAgentUnsentRequestFailsAtOnce(t *testing.T) {
	r, path, _ := sshRunner(t, Config{})
	r.OnSSHAgentRequest(func(proto.SSHAgentRequest) bool { return false })
	conn := dialAccess(t, path)
	for range SSHAgentRequests + 1 {
		sendSSH(t, conn, 13)
		wantSSH(t, conn, 5)
	}
}

func TestSSHAgentClosesTheNinthConnection(t *testing.T) {
	_, path, _ := sshRunner(t, Config{})
	for range SSHAgentConnections {
		conn := dialAccess(t, path)
		// An answer shows the connection is being served.
		sendSSH(t, conn, 1)
		wantSSH(t, conn, 5)
	}
	if got := wantClosed(t, dialAccess(t, path)); len(got) != 0 {
		t.Fatalf("got %v", got)
	}
}

func TestSSHAgentRefusesAnotherUser(t *testing.T) {
	path := sshPath(t)
	r := New(Config{SSHAgentSocket: path, Log: func(string, ...any) {}})
	seen := make(chan proto.SSHAgentRequest, 1)
	r.OnSSHAgentRequest(func(m proto.SSHAgentRequest) bool { seen <- m; return true })
	// The socket is for another uid than the one that connects.
	r.openSSHAgent(os.Getuid()+1, os.Getgid())
	t.Cleanup(r.closeSSHAgent)
	if r.sshAgent == nil {
		t.Skip("the socket cannot be given to another user here")
	}
	conn := dialAccess(t, path)
	_, _ = conn.Write(framed(11))
	if got, _ := io.ReadAll(conn); len(got) != 0 {
		t.Fatalf("another user got %v", got)
	}
	noRequest(t, seen)
}

func TestSSHAgentSocketReplacesALinkAndRefusesALinkedFolder(t *testing.T) {
	path := sshPath(t)
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(dir, "target")
	if err := os.WriteFile(target, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	r := New(Config{SSHAgentSocket: path, Log: func(string, ...any) {}})
	r.openSSHAgent(os.Getuid(), os.Getgid())
	t.Cleanup(r.closeSSHAgent)
	info, err := os.Lstat(path)
	if err != nil || info.Mode().Type() != os.ModeSocket {
		t.Fatalf("the link was not replaced: %v %v", info, err)
	}
	kept, err := os.Stat(target)
	if data, rerr := os.ReadFile(target); err != nil || rerr != nil || string(data) != "keep" || kept.Mode().Perm() != 0o644 {
		t.Fatalf("the link's target changed: %v %v", kept, err)
	}
	r.closeSSHAgent()

	linked := filepath.Join(filepath.Dir(dir), "linked")
	if err := os.Symlink(dir, linked); err != nil {
		t.Fatal(err)
	}
	r = New(Config{SSHAgentSocket: filepath.Join(linked, "s.sock"), Log: func(string, ...any) {}})
	r.openSSHAgent(os.Getuid(), os.Getgid())
	t.Cleanup(r.closeSSHAgent)
	if r.sshAgent != nil || r.sshAuthSock() != "" {
		t.Fatal("a socket was made below a linked folder")
	}
}

func TestSSHAgentEndOfRunReleasesAWaitingRequest(t *testing.T) {
	r, path, seen := sshRunner(t, Config{})
	waiting := dialAccess(t, path)
	sendSSH(t, waiting, 13)
	m := next(t, seen)
	idle := dialAccess(t, path)
	done := make(chan struct{})
	go func() { r.Stop(); close(done) }()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("the end of the run waits for the socket")
	}
	wantClosed(t, waiting)
	wantClosed(t, idle)
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		t.Fatalf("the socket is left: %v", err)
	}
	r.SSHAgentReply(proto.SSHAgentReply{ID: m.ID, Message: []byte{14}})
}

// sshEnvironment runs one agent and returns its environment.
func sshEnvironment(t *testing.T, on bool) ([]string, string) {
	t.Helper()
	path := sshPath(t)
	e := newEnv(t, func(c *Config) { c.SSHAgentSocket = path })
	e.configure(func(m *proto.ConfigureRun) {
		m.SSHAgent = on
		m.Environment = map[string]string{"SSH_AUTH_SOCK": "/given/agent"}
	}, "/usr/bin/true")
	h := e.connect()
	if err := e.r.Start(ttys()); err != nil {
		t.Fatal(err)
	}
	h.collect()
	return e.spawn.last().Env, path
}

func TestSSHAuthSockOnlyWhenOn(t *testing.T) {
	env, path := sshEnvironment(t, true)
	if !slices.Contains(env, "SSH_AUTH_SOCK="+path) || slices.Contains(env, "SSH_AUTH_SOCK=/given/agent") {
		t.Fatalf("on: %q", env)
	}
	env, path = sshEnvironment(t, false)
	if !slices.Contains(env, "SSH_AUTH_SOCK=/given/agent") {
		t.Fatalf("off: %q", env)
	}
	if _, err := os.Lstat(filepath.Dir(path)); !os.IsNotExist(err) {
		t.Fatalf("off made a socket: %v", err)
	}
}
