package run

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// The user manager before the agent starts (stage K, finding 2 of the first
// k-containers run). Rootless Podman serves its Docker API on
// /run/user/<uid>/podman/podman.sock, a socket of the user's systemd manager
// (podman.socket, enabled in the base image, with lingering on). When that
// manager does not run, `docker compose` cannot connect. So the guest agent
// (root) starts user@<uid>.service before it starts the agent, waits for the
// socket, and starts podman.socket in the user manager when the socket did
// not come. Each step is bounded; a failure is logged and the agent starts
// anyway.

const (
	// UserManagerCommandWait bounds one systemctl command.
	UserManagerCommandWait = 10 * time.Second
	// UserManagerSocketWait bounds the wait for the Podman socket.
	UserManagerSocketWait = 5 * time.Second
	// userManagerPoll is how often the wait looks for the socket.
	userManagerPoll = 100 * time.Millisecond
)

// CommandRunner runs the program at path with args, without a shell, and
// ends it when ctx ends. It returns the combined output.
type CommandRunner func(ctx context.Context, path string, args ...string) ([]byte, error)

// ExecCommand is the CommandRunner of the system.
func ExecCommand(ctx context.Context, path string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin"}
	cmd.WaitDelay = time.Second
	return cmd.CombinedOutput()
}

// UserManager starts the user's systemd manager and Podman socket. The zero
// value of each field means the system's default.
type UserManager struct {
	Podman      string // /usr/bin/podman; without it nothing is done
	Systemctl   string // /usr/bin/systemctl
	RunUserDir  string // /run/user
	Run         CommandRunner
	Exists      func(path string) bool
	CommandWait time.Duration
	SocketWait  time.Duration
	Poll        time.Duration
	Log         func(format string, args ...any)
}

func (u UserManager) withDefaults() UserManager {
	if u.Podman == "" {
		u.Podman = "/usr/bin/podman"
	}
	if u.Systemctl == "" {
		u.Systemctl = "/usr/bin/systemctl"
	}
	if u.RunUserDir == "" {
		u.RunUserDir = "/run/user"
	}
	if u.Run == nil {
		u.Run = ExecCommand
	}
	if u.Exists == nil {
		u.Exists = func(path string) bool {
			_, err := os.Lstat(path)
			return err == nil
		}
	}
	if u.CommandWait <= 0 {
		u.CommandWait = UserManagerCommandWait
	}
	if u.SocketWait <= 0 {
		u.SocketWait = UserManagerSocketWait
	}
	if u.Poll <= 0 {
		u.Poll = userManagerPoll
	}
	if u.Log == nil {
		u.Log = func(string, ...any) {}
	}
	return u
}

// validUserName is the shape of a Linux user name the step passes to
// systemctl: letters, digits, '_' and '-', not starting with '-'.
func validUserName(name string) bool {
	if name == "" || len(name) > 32 || name[0] == '-' {
		return false
	}
	for _, c := range name {
		ok := c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
			c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

// Ensure makes the user manager of uid and its Podman socket run. It does
// nothing for root, without Podman, or for a user name of another shape. It
// never fails: each failure is logged.
func (u UserManager) Ensure(uid int, name string) {
	u = u.withDefaults()
	if uid <= 0 || !u.Exists(u.Podman) {
		return
	}
	if !validUserName(name) {
		u.Log("user manager: user name %q has an unexpected shape; not started", name)
		return
	}
	u.run("start", "user@"+strconv.Itoa(uid)+".service")
	sock := filepath.Join(u.RunUserDir, strconv.Itoa(uid), "podman", "podman.sock")
	if u.waitFor(sock) {
		return
	}
	u.run("--machine="+name+"@", "--user", "start", "podman.socket")
	if !u.waitFor(sock) {
		u.Log("user manager: %s did not appear; docker and docker compose will not connect", sock)
	}
}

// run runs systemctl with args under CommandWait and logs a failure.
func (u UserManager) run(args ...string) {
	ctx, cancel := context.WithTimeout(context.Background(), u.CommandWait)
	defer cancel()
	out, err := u.Run(ctx, u.Systemctl, args...)
	if err != nil {
		u.Log("user manager: systemctl %s: %v: %s", strings.Join(args, " "), err,
			strings.TrimSpace(string(bytes.ToValidUTF8(out, nil))))
	}
}

// waitFor looks for path until SocketWait has passed. True when it exists.
func (u UserManager) waitFor(path string) bool {
	deadline := time.Now().Add(u.SocketWait)
	for {
		if u.Exists(path) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(u.Poll)
	}
}
