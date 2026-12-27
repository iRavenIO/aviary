// Package sshgate is the SSH gate of the guest: the
// host reaches an sshd over one vsock connection per SSH connection. The
// guest listens on no TCP port. sshd runs as root, started for one connection
// only (-i), with a config and an authorized key that only root can change.
package sshgate

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// MaxConnections is the number of SSH connections served at once.
const MaxConnections = 4

const (
	// ConfigDir holds the gate's files, all owned by root.
	ConfigDir = "/etc/aviary/ssh"
	// SSHDPath is the sshd the gate starts.
	SSHDPath = "/usr/sbin/sshd"
	// RunDir is the privilege separation folder of sshd.
	RunDir = "/run/sshd"

	hostKeyName    = "ssh_host_ed25519_key"
	authKeysName   = "authorized_keys"
	configFileName = "sshd_config"

	maxLogLine  = 512
	maxLogLines = 200
	waitDelay   = 2 * time.Second
)

// Command is one program to run.
type Command struct {
	Path   string
	Args   []string
	Stdin  io.Reader
	Stdout io.Writer
	Stderr io.Writer
}

// Runner runs a command and waits for it. It returns when ctx ends, after
// stopping the program.
type Runner func(ctx context.Context, c Command) error

// ExecRunner runs the program with os/exec. Stdin and Stdout are given to the
// program through pipes of its own, copied here: os/exec would otherwise wait
// for the copy of a connection that the host never writes to or closes, and
// Wait would not return after the program exited (the hang seen when PAM
// refused a login). Here Wait returns when the program has exited; the caller
// closes the connection, which ends the copy of stdin.
func ExecRunner(ctx context.Context, c Command) error {
	cmd := exec.CommandContext(ctx, c.Path, c.Args...)
	cmd.Stderr = c.Stderr
	cmd.WaitDelay = waitDelay
	var inW, outR *os.File
	var closeAfterStart []*os.File
	if c.Stdin != nil {
		r, w, err := os.Pipe()
		if err != nil {
			return err
		}
		cmd.Stdin, inW = r, w
		closeAfterStart = append(closeAfterStart, r)
		defer func() { _ = w.Close() }() // best effort; may be closed already
	}
	if c.Stdout != nil {
		r, w, err := os.Pipe()
		if err != nil {
			return err
		}
		cmd.Stdout, outR = w, r
		closeAfterStart = append(closeAfterStart, w)
		defer func() { _ = r.Close() }() // best effort; may be closed already
	}
	err := cmd.Start()
	for _, f := range closeAfterStart {
		_ = f.Close()
	}
	if err != nil {
		return err
	}
	if inW != nil {
		go func() {
			_, _ = io.Copy(inW, c.Stdin)
			_ = inW.Close()
		}()
	}
	outDone := make(chan struct{})
	if outR != nil {
		go func() {
			_, _ = io.Copy(c.Stdout, outR)
			close(outDone)
		}()
	} else {
		close(outDone)
	}
	err = cmd.Wait()
	// What the program wrote last still goes out, for a moment.
	select {
	case <-outDone:
	case <-time.After(waitDelay):
	}
	return err
}

// Gate is the SSH gate. The zero value is not usable; use New.
type Gate struct {
	// ConfigDir, SSHDPath and RunDir are the places of the files; tests
	// replace them.
	ConfigDir string
	SSHDPath  string
	RunDir    string
	// Run runs sshd and ssh-keygen.
	Run Runner
	// Logf writes one line to the guest log.
	Logf func(format string, args ...any)
	// NologinPaths are files whose presence makes PAM refuse every login
	// (pam_nologin): systemd removes /run/nologin when the boot is done. A
	// connection waits until none exists, polling every NologinPoll, at most
	// NologinLimit. Empty means no wait.
	NologinPaths []string
	NologinPoll  time.Duration
	NologinLimit time.Duration

	mu         sync.Mutex
	configured bool
	active     int
}

// New returns a gate with the real places.
func New() *Gate {
	return &Gate{ConfigDir: ConfigDir, SSHDPath: SSHDPath, RunDir: RunDir, Run: ExecRunner, Logf: log.Printf,
		NologinPaths: []string{"/run/nologin", "/etc/nologin"}, NologinPoll: 200 * time.Millisecond, NologinLimit: 90 * time.Second}
}

// Default is the gate of this guest.
var Default = New()

// Configure writes the gate's files on Default.
func Configure(cfg *proto.SSHConfig) error { return Default.Configure(cfg) }

// Serve serves one SSH connection on Default.
func Serve(ctx context.Context, conn net.Conn) error { return Default.Serve(ctx, conn) }

// AuthorizedKeyOptions precede the key in authorized_keys: no forwarding of
// any kind, no agent, no X11, no user rc; a terminal is allowed.
const AuthorizedKeyOptions = "restrict,pty "

// SSHDConfig is the text of sshd_config for a config directory.
func SSHDConfig(dir string) string {
	lines := []string{
		"HostKey " + filepath.Join(dir, hostKeyName),
		"AuthorizedKeysFile " + filepath.Join(dir, authKeysName),
		"AllowUsers agent",
		"PasswordAuthentication no",
		"KbdInteractiveAuthentication no",
		"PubkeyAuthentication yes",
		"PermitRootLogin no",
		"AllowAgentForwarding no",
		"AllowTcpForwarding no",
		"AllowStreamLocalForwarding no",
		"X11Forwarding no",
		"PermitTunnel no",
		"PermitUserEnvironment no",
		"DisableForwarding yes",
		"PermitListen none",
		"PermitOpen none",
		"AuthenticationMethods publickey",
		"ClientAliveInterval 60",
		"ClientAliveCountMax 3",
		"UsePAM yes",
		"Subsystem sftp internal-sftp",
	}
	return strings.Join(lines, "\n") + "\n"
}

// Configure writes the config folder, the authorized key, the host key (when
// missing) and the sshd config, and makes the privilege separation folder.
// The key is checked again here: this code runs as root.
func (g *Gate) Configure(cfg *proto.SSHConfig) error {
	if cfg == nil {
		return errors.New("sshgate: no ssh configuration")
	}
	if err := cfg.Validate(); err != nil {
		return err
	}
	if err := os.MkdirAll(g.ConfigDir, 0o755); err != nil {
		return fmt.Errorf("sshgate: %w", err)
	}
	if err := os.Chmod(g.ConfigDir, 0o755); err != nil {
		return fmt.Errorf("sshgate: %w", err)
	}
	if err := os.MkdirAll(g.RunDir, 0o755); err != nil {
		return fmt.Errorf("sshgate: %w", err)
	}
	if err := os.Chmod(g.RunDir, 0o755); err != nil {
		return fmt.Errorf("sshgate: %w", err)
	}
	if err := writeAtomic(filepath.Join(g.ConfigDir, authKeysName), []byte(AuthorizedKeyOptions+cfg.AuthorizedKey+"\n"), 0o644); err != nil {
		return err
	}
	hostKey := filepath.Join(g.ConfigDir, hostKeyName)
	if _, err := os.Stat(hostKey); errors.Is(err, os.ErrNotExist) {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		var out bytes.Buffer
		err := g.Run(ctx, Command{Path: "ssh-keygen", Args: []string{"-q", "-t", "ed25519", "-N", "", "-f", hostKey}, Stdout: &out, Stderr: &out})
		if err != nil {
			return fmt.Errorf("sshgate: ssh-keygen: %w: %s", err, strings.TrimSpace(out.String()))
		}
		if err := os.Chmod(hostKey, 0o600); err != nil {
			return fmt.Errorf("sshgate: %w", err)
		}
	} else if err != nil {
		return fmt.Errorf("sshgate: %w", err)
	}
	if err := writeAtomic(filepath.Join(g.ConfigDir, configFileName), []byte(SSHDConfig(g.ConfigDir)), 0o644); err != nil {
		return err
	}
	g.mu.Lock()
	g.configured = true
	g.mu.Unlock()
	return nil
}

// writeAtomic writes a file through a temporary file and a rename.
func writeAtomic(path string, data []byte, mode os.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-"+filepath.Base(path)+"-")
	if err != nil {
		return fmt.Errorf("sshgate: %w", err)
	}
	name := tmp.Name()
	fail := func(err error) error {
		_ = tmp.Close()     // cleanup after a failure; the first error is returned
		_ = os.Remove(name) // same
		return fmt.Errorf("sshgate: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		return fail(err)
	}
	if err := tmp.Chmod(mode); err != nil {
		return fail(err)
	}
	if err := tmp.Sync(); err != nil {
		return fail(err)
	}
	if err := tmp.Close(); err != nil {
		return fail(err)
	}
	if err := os.Rename(name, path); err != nil {
		_ = os.Remove(name) // cleanup after a failure; the rename error is returned
		return fmt.Errorf("sshgate: %w", err)
	}
	return nil
}

// Serve joins one connection to a sshd for it, and returns when sshd ends.
// It closes conn in every case. It refuses, writing nothing, when Configure
// did not work, when sshd is missing, or when MaxConnections are in use.
func (g *Gate) Serve(ctx context.Context, conn net.Conn) error {
	defer func() { _ = conn.Close() }() // best effort; the peer may have closed it
	g.mu.Lock()
	configured := g.configured
	g.mu.Unlock()
	if !configured {
		g.Logf("ssh channel: the run has no ssh configuration; connection closed")
		return errors.New("sshgate: not configured")
	}
	if _, err := os.Stat(g.SSHDPath); err != nil {
		g.Logf("ssh channel: %s is missing; connection closed", g.SSHDPath)
		return fmt.Errorf("sshgate: sshd is missing: %w", err)
	}
	g.mu.Lock()
	if g.active >= MaxConnections {
		g.mu.Unlock()
		g.Logf("ssh channel: %d connections are open; connection closed", MaxConnections)
		return errors.New("sshgate: too many connections")
	}
	g.active++
	g.mu.Unlock()
	defer func() {
		g.mu.Lock()
		g.active--
		g.mu.Unlock()
	}()

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	if err := g.waitNologin(ctx); err != nil {
		return err
	}
	stderr := &lineLog{logf: g.Logf}
	defer stderr.Flush()
	err := g.Run(ctx, Command{
		Path:   g.SSHDPath,
		Args:   []string{"-i", "-f", filepath.Join(g.ConfigDir, configFileName), "-e"},
		Stdin:  &endWatch{r: conn, end: cancel},
		Stdout: conn,
		Stderr: stderr,
	})
	g.Logf("ssh channel: sshd ended: %s", exitText(err))
	if err != nil && ctx.Err() == nil {
		return fmt.Errorf("sshgate: sshd: %w", err)
	}
	return nil
}

// exitText says how sshd ended, for the log.
func exitText(err error) string {
	if err == nil {
		return "exit status 0"
	}
	return err.Error()
}

// waitNologin waits until none of the nologin files exists, so sshd is not
// started while PAM would refuse the login. Past the limit, or when ctx ends,
// the connection is refused with one log line.
func (g *Gate) waitNologin(ctx context.Context) error {
	present := func() string {
		for _, p := range g.NologinPaths {
			if _, err := os.Lstat(p); err == nil {
				return p
			}
		}
		return ""
	}
	first := present()
	if first == "" {
		return nil
	}
	poll := g.NologinPoll
	if poll <= 0 {
		poll = 200 * time.Millisecond
	}
	deadline := time.NewTimer(g.NologinLimit)
	defer deadline.Stop()
	tick := time.NewTicker(poll)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			g.Logf("ssh channel: the connection ended while %s existed", first)
			return ctx.Err()
		case <-deadline.C:
			g.Logf("ssh channel: %s still exists after %s; connection refused", first, g.NologinLimit)
			return errors.New("sshgate: logins are not open yet")
		case <-tick.C:
			if first = present(); first == "" {
				return nil
			}
		}
	}
}

// endWatch calls end when its reader fails or ends: the host closed the
// connection, so sshd is stopped.
type endWatch struct {
	r   io.Reader
	end func()
}

func (e *endWatch) Read(p []byte) (int, error) {
	n, err := e.r.Read(p)
	if err != nil {
		e.end()
	}
	return n, err
}

// lineLog writes what sshd says on stderr to the guest log, line by line. A
// line is cut at maxLogLine bytes and a connection logs at most maxLogLines.
type lineLog struct {
	logf  func(string, ...any)
	mu    sync.Mutex
	buf   []byte
	lines int
}

func (l *lineLog) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, b := range p {
		if b == '\n' {
			l.emit()
			continue
		}
		if len(l.buf) < maxLogLine {
			l.buf = append(l.buf, b)
		}
	}
	return len(p), nil
}

// Flush logs a last line that has no line break.
func (l *lineLog) Flush() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.buf) > 0 {
		l.emit()
	}
}

func (l *lineLog) emit() {
	line := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return '?'
		}
		return r
	}, string(l.buf))
	l.buf = l.buf[:0]
	l.lines++
	if l.lines <= maxLogLines {
		l.logf("sshd: %s", line)
	}
}
