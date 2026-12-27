package sshgate

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

const goodKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample aviary"

const wantConfig = `HostKey DIR/ssh_host_ed25519_key
AuthorizedKeysFile DIR/authorized_keys
AllowUsers agent
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
AllowAgentForwarding no
AllowTcpForwarding no
AllowStreamLocalForwarding no
X11Forwarding no
PermitTunnel no
PermitUserEnvironment no
DisableForwarding yes
PermitListen none
PermitOpen none
AuthenticationMethods publickey
ClientAliveInterval 60
ClientAliveCountMax 3
UsePAM yes
Subsystem sftp internal-sftp
`

type logs struct {
	mu    sync.Mutex
	lines []string
}

func (l *logs) logf(f string, a ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, strings.TrimSpace(fmt.Sprintf(f, a...)))
}

func newGate(t *testing.T, run Runner) (*Gate, *logs, string) {
	t.Helper()
	root := t.TempDir()
	sshd := filepath.Join(root, "sshd")
	if err := os.WriteFile(sshd, []byte("x"), 0o755); err != nil {
		t.Fatal(err)
	}
	l := &logs{}
	g := &Gate{ConfigDir: filepath.Join(root, "etc", "ssh"), SSHDPath: sshd, RunDir: filepath.Join(root, "run", "sshd"), Run: run, Logf: l.logf}
	return g, l, root
}

// keygenRunner makes the host key as ssh-keygen would, and blocks sshd until
// release closes or the context ends.
func keygenRunner(release chan struct{}, started chan<- struct{}) Runner {
	return func(ctx context.Context, c Command) error {
		if c.Path == "ssh-keygen" {
			return os.WriteFile(c.Args[len(c.Args)-1], []byte("key"), 0o600)
		}
		if started != nil {
			started <- struct{}{}
		}
		select {
		case <-release:
		case <-ctx.Done():
		}
		return nil
	}
}

func TestConfigureWritesTheFiles(t *testing.T) {
	g, _, _ := newGate(t, keygenRunner(nil, nil))
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	cfg, err := os.ReadFile(filepath.Join(g.ConfigDir, "sshd_config"))
	if err != nil {
		t.Fatal(err)
	}
	if want := strings.ReplaceAll(wantConfig, "DIR", g.ConfigDir); string(cfg) != want {
		t.Fatalf("sshd_config is\n%s\nwant\n%s", cfg, want)
	}
	for name, mode := range map[string]os.FileMode{"authorized_keys": 0o644, "sshd_config": 0o644, "ssh_host_ed25519_key": 0o600} {
		st, err := os.Stat(filepath.Join(g.ConfigDir, name))
		if err != nil || st.Mode().Perm() != mode {
			t.Fatalf("%s: %v, %v", name, st, err)
		}
	}
	keys, _ := os.ReadFile(filepath.Join(g.ConfigDir, "authorized_keys"))
	if string(keys) != "restrict,pty "+goodKey+"\n" {
		t.Fatalf("authorized_keys is %q", keys)
	}
	for _, d := range []string{g.ConfigDir, g.RunDir} {
		if st, err := os.Stat(d); err != nil || st.Mode().Perm() != 0o755 {
			t.Fatalf("%s: %v, %v", d, st, err)
		}
	}
	entries, _ := os.ReadDir(g.ConfigDir)
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".tmp-") {
			t.Fatalf("temporary file %s left", e.Name())
		}
	}
}

func TestConfigureKeepsAnExistingHostKey(t *testing.T) {
	g, _, _ := newGate(t, func(context.Context, Command) error { t.Fatal("ssh-keygen ran"); return nil })
	_ = os.MkdirAll(g.ConfigDir, 0o755)
	_ = os.WriteFile(filepath.Join(g.ConfigDir, "ssh_host_ed25519_key"), []byte("old"), 0o600)
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
}

func pipe() (net.Conn, net.Conn) { return net.Pipe() }

func TestServeRefusedBeforeConfigure(t *testing.T) {
	ran := false
	g, l, _ := newGate(t, func(context.Context, Command) error { ran = true; return nil })
	a, b := pipe()
	if err := g.Serve(context.Background(), a); err == nil || ran {
		t.Fatalf("served before Configure: %v, ran %v", err, ran)
	}
	assertClosedEmpty(t, b)
	if len(l.lines) != 1 {
		t.Fatalf("log: %v", l.lines)
	}
}

func TestServeRefusedWhenSSHDIsMissing(t *testing.T) {
	ran := false
	g, l, _ := newGate(t, keygenRunner(nil, nil))
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	g.SSHDPath = filepath.Join(t.TempDir(), "no-sshd")
	g.Run = func(context.Context, Command) error { ran = true; return nil }
	a, b := pipe()
	if err := g.Serve(context.Background(), a); err == nil || ran {
		t.Fatalf("served without sshd: %v, ran %v", err, ran)
	}
	assertClosedEmpty(t, b)
	if len(l.lines) != 1 || !strings.Contains(l.lines[0], "missing") {
		t.Fatalf("log: %v", l.lines)
	}
}

// assertClosedEmpty checks that the peer sees an end of file and no byte.
func assertClosedEmpty(t *testing.T, c net.Conn) {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	buf := make([]byte, 8)
	if n, err := c.Read(buf); n != 0 || err == nil {
		t.Fatalf("read %d bytes, %v; want a closed connection with nothing written", n, err)
	}
}

func TestTheFifthConnectionIsRefused(t *testing.T) {
	release := make(chan struct{})
	started := make(chan struct{}, MaxConnections)
	g, _, _ := newGate(t, keygenRunner(release, started))
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for range MaxConnections {
		a, _ := pipe()
		wg.Add(1)
		go func() { defer wg.Done(); _ = g.Serve(context.Background(), a) }()
	}
	for range MaxConnections {
		select {
		case <-started:
		case <-time.After(5 * time.Second):
			t.Fatal("sshd did not start")
		}
	}
	a, b := pipe()
	if err := g.Serve(context.Background(), a); err == nil || !strings.Contains(err.Error(), "too many") {
		t.Fatalf("fifth connection: %v", err)
	}
	assertClosedEmpty(t, b)
	close(release)
	wg.Wait()
	// The slots are free again.
	g.Run = func(context.Context, Command) error { return nil }
	c, d := pipe()
	go func() { _ = d.Close() }()
	if err := g.Serve(context.Background(), c); err != nil {
		t.Fatalf("after the others ended: %v", err)
	}
}

func TestSSHDStopsWhenTheConnectionCloses(t *testing.T) {
	g, _, _ := newGate(t, nil)
	g.Run = func(ctx context.Context, c Command) error {
		if c.Path == "ssh-keygen" {
			return os.WriteFile(c.Args[len(c.Args)-1], []byte("key"), 0o600)
		}
		buf := make([]byte, 4)
		_, _ = c.Stdin.Read(buf) // like sshd: ends when stdin ends
		<-ctx.Done()
		return nil
	}
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	a, b := pipe()
	done := make(chan error, 1)
	go func() { done <- g.Serve(context.Background(), a) }()
	_ = b.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Serve did not return after the peer closed")
	}
}

func TestSSHDStopsWhenTheContextEnds(t *testing.T) {
	g, _, _ := newGate(t, keygenRunner(nil, nil))
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	a, _ := pipe()
	done := make(chan struct{})
	go func() { _ = g.Serve(ctx, a); close(done) }()
	time.Sleep(50 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Serve did not return after the context ended")
	}
}

// A key that fails validation never reaches the files: not through Configure,
// which checks again as root, and not through the decoder.
func TestConfigureRefusesABadKey(t *testing.T) {
	bad := map[string]string{
		"empty":     "",
		"rsa":       "ssh-rsa AAAAB3NzaC1yc2E x",
		"no body":   "ssh-ed25519 ",
		"two lines": goodKey + "\nssh-ed25519 AAAA other",
		"carriage":  goodKey + "\r",
		"option":    `command="/bin/sh" ` + goodKey,
		"nul":       "ssh-ed25519 AAAA\x00x",
		"escape":    "ssh-ed25519 AAAA\x1bx",
		"too long":  "ssh-ed25519 " + strings.Repeat("A", 501),
		"bad utf8":  "ssh-ed25519 \xff\xfe",
	}
	for name, key := range bad {
		g, _, _ := newGate(t, keygenRunner(nil, nil))
		if err := g.Configure(&proto.SSHConfig{AuthorizedKey: key}); err == nil {
			t.Errorf("%s: accepted", name)
		}
		if _, err := os.Stat(filepath.Join(g.ConfigDir, "authorized_keys")); err == nil {
			t.Errorf("%s: authorized_keys was written", name)
		}
	}
}

func TestStderrIsLoggedBoundedLineByLine(t *testing.T) {
	l := &logs{}
	w := &lineLog{logf: l.logf}
	_, _ = w.Write([]byte("one\ntw"))
	_, _ = w.Write([]byte("o\n" + strings.Repeat("x", 5000) + "\nlast"))
	w.Flush()
	if len(l.lines) != 4 || l.lines[0] != "sshd: one" || l.lines[1] != "sshd: two" || len(l.lines[2]) != len("sshd: ")+maxLogLine || l.lines[3] != "sshd: last" {
		t.Fatalf("lines: %q", l.lines)
	}
	for range 500 {
		_, _ = w.Write([]byte("y\n"))
	}
	if len(l.lines) != maxLogLines {
		t.Fatalf("%d lines logged, want %d", len(l.lines), maxLogLines)
	}
}

// The first connection of a boot comes while /run/nologin exists: sshd is not
// started until it is gone.
func TestServeWaitsForNologinToGo(t *testing.T) {
	ran := make(chan struct{}, 1)
	g, _, root := newGate(t, func(ctx context.Context, c Command) error {
		if c.Path == "ssh-keygen" {
			return os.WriteFile(c.Args[len(c.Args)-1], []byte("key"), 0o600)
		}
		ran <- struct{}{}
		return nil
	})
	nologin := filepath.Join(root, "nologin")
	if err := os.WriteFile(nologin, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	g.NologinPaths = []string{nologin, filepath.Join(root, "etc-nologin")}
	g.NologinPoll, g.NologinLimit = 5*time.Millisecond, 10*time.Second
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	a, b := net.Pipe()
	defer func() { _ = b.Close() }()
	done := make(chan error, 1)
	go func() { done <- g.Serve(context.Background(), a) }()
	select {
	case <-ran:
		t.Fatal("sshd started while nologin existed")
	case <-time.After(100 * time.Millisecond):
	}
	_ = os.Remove(nologin)
	select {
	case <-ran:
	case <-time.After(5 * time.Second):
		t.Fatal("sshd did not start after nologin went")
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

// Negative: past the limit the connection is refused and sshd never runs.
func TestServeRefusesWhenNologinStays(t *testing.T) {
	ran := false
	g, l, root := newGate(t, func(ctx context.Context, c Command) error {
		if c.Path != "ssh-keygen" {
			ran = true
			return nil
		}
		return os.WriteFile(c.Args[len(c.Args)-1], []byte("key"), 0o600)
	})
	nologin := filepath.Join(root, "nologin")
	_ = os.WriteFile(nologin, nil, 0o644)
	g.NologinPaths = []string{nologin}
	g.NologinPoll, g.NologinLimit = 5*time.Millisecond, 50*time.Millisecond
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	a, b := net.Pipe()
	defer func() { _ = b.Close() }()
	if err := g.Serve(context.Background(), a); err == nil || ran {
		t.Fatalf("err %v, ran %v", err, ran)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	n := 0
	for _, line := range l.lines {
		if strings.Contains(line, "connection refused") {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("log %q", l.lines)
	}
}

func TestServeLogsSSHDExit(t *testing.T) {
	g, l, _ := newGate(t, func(ctx context.Context, c Command) error {
		if c.Path == "ssh-keygen" {
			return os.WriteFile(c.Args[len(c.Args)-1], []byte("key"), 0o600)
		}
		return errors.New("exit status 255")
	})
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	a, b := net.Pipe()
	defer func() { _ = b.Close() }()
	_ = g.Serve(context.Background(), a)
	l.mu.Lock()
	defer l.mu.Unlock()
	if !slices.Contains(l.lines, "ssh channel: sshd ended: exit status 255") {
		t.Fatalf("log %q", l.lines)
	}
}

// A real program that exits at once while the host never writes: Serve must
// return and close the connection, not wait for the copy of the connection
// into the program's stdin to end (the hang seen when PAM refused the login).
func TestServeReturnsAndClosesWhenSSHDExitsAtOnce(t *testing.T) {
	g, l, _ := newGate(t, func(ctx context.Context, c Command) error {
		if c.Path == "ssh-keygen" {
			return os.WriteFile(c.Args[len(c.Args)-1], []byte("key"), 0o600)
		}
		c.Path, c.Args = "/bin/sh", []string{"-c", "exit 3"}
		return ExecRunner(ctx, c)
	})
	if err := g.Configure(&proto.SSHConfig{AuthorizedKey: goodKey}); err != nil {
		t.Fatal(err)
	}
	a, b := net.Pipe()
	defer func() { _ = b.Close() }()
	done := make(chan error, 1)
	go func() { done <- g.Serve(context.Background(), a) }()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("exit status 3 was reported as success")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Serve did not return after sshd exited")
	}
	// The other side sees the close: a read ends at once.
	_ = b.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := b.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the connection was not closed: %v", err)
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if !slices.ContainsFunc(l.lines, func(s string) bool { return strings.Contains(s, "sshd ended: exit status 3") }) {
		t.Fatalf("log %q", l.lines)
	}
}
