//go:build linux

package browser

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strconv"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// stopGrace is how long Chromium has to end after SIGTERM before SIGKILL.
// 5 seconds.
const stopGrace = 5 * time.Second

// LaunchChromium starts Chromium as the user browser (uid 1001, groups
// browser and agent) with the pipe on fds 3 and 4. The proxy's ends of
// the pipe are close-on-exec, so no other process of the VM inherits them.
func LaunchChromium(ctx context.Context) (*Pipe, error) {
	cred, err := browserCredential()
	if err != nil {
		return nil, err
	}
	agentUID, agentGID, err := lookupUser(AgentUser)
	if err != nil {
		return nil, err
	}
	if err := ownedDir(ProfileDir, int(cred.Uid), int(cred.Gid), 0o700); err != nil {
		return nil, err
	}
	// Mode 2775, group agent, so Chromium (in group agent) writes and
	// the agent reads.
	if err := ownedDir(DownloadDir, agentUID, agentGID, unix.S_ISGID|0o775); err != nil {
		return nil, err
	}
	// The run CA in the NSS database first; no browser without it.
	if err := TrustRunCA(ctx, runRoot, RunCAPath); err != nil {
		return nil, err
	}
	cmdR, cmdW, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	outR, outW, err := os.Pipe()
	if err != nil {
		_ = cmdR.Close()
		_ = cmdW.Close()
		return nil, err
	}
	cmd := exec.Command(ChromePath, Args(StartPageOf(ctx))...)
	cmd.Env = Env()
	cmd.Dir = HomeDir
	cmd.ExtraFiles = []*os.File{cmdR, outW} // fds 3 and 4
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Credential: cred,
		Setpgid:    true,
		Pdeathsig:  syscall.SIGKILL,
	}
	err = cmd.Start()
	_ = cmdR.Close()
	_ = outW.Close()
	if err != nil {
		_ = cmdW.Close()
		_ = outR.Close()
		return nil, fmt.Errorf("browser: start chromium: %w", err)
	}
	done := make(chan struct{})
	go func() {
		_ = cmd.Wait()
		close(done)
	}()
	var once sync.Once
	stop := func() {
		once.Do(func() {
			_ = cmdW.Close()
			pgid := -cmd.Process.Pid
			_ = syscall.Kill(pgid, syscall.SIGTERM)
			select {
			case <-done:
			case <-time.After(stopGrace):
				_ = syscall.Kill(pgid, syscall.SIGKILL)
				<-done
			}
			_ = outR.Close()
		})
	}
	return &Pipe{In: cmdW, Out: outR, Stop: stop}, nil
}

func lookupUser(name string) (uid, gid int, err error) {
	u, err := user.Lookup(name)
	if err != nil {
		return 0, 0, fmt.Errorf("browser: user %s: %w", name, err)
	}
	uid, err1 := strconv.Atoi(u.Uid)
	gid, err2 := strconv.Atoi(u.Gid)
	if err := errors.Join(err1, err2); err != nil {
		return 0, 0, fmt.Errorf("browser: user %s: %w", name, err)
	}
	return uid, gid, nil
}

// browserCredential is the user browser with its own group and the group
// agent. A browser user with another uid is refused.
func browserCredential() (*syscall.Credential, error) {
	uid, gid, err := lookupUser(BrowserUser)
	if err != nil {
		return nil, err
	}
	if uid != BrowserUID {
		return nil, fmt.Errorf("browser: user %s has uid %d, not %d", BrowserUser, uid, BrowserUID)
	}
	g, err := user.LookupGroup(AgentUser)
	if err != nil {
		return nil, fmt.Errorf("browser: group %s: %w", AgentUser, err)
	}
	agentGID, err := strconv.Atoi(g.Gid)
	if err != nil {
		return nil, fmt.Errorf("browser: group %s: %w", AgentUser, err)
	}
	return &syscall.Credential{Uid: uint32(uid), Gid: uint32(gid), Groups: []uint32{uint32(gid), uint32(agentGID)}}, nil
}

// ownedDir makes the folder path (its parent must exist) and gives it the
// owner and mode, through a descriptor opened without following a link.
// This runs as root on a path a user may control (/home/agent): a link put
// in its place is refused, never followed.
func ownedDir(path string, uid, gid int, mode uint32) error {
	if err := unix.Mkdir(path, 0o700); err != nil && !errors.Is(err, unix.EEXIST) {
		return fmt.Errorf("browser: make %s: %w", path, err)
	}
	parent, err := unix.Open(filepath.Dir(path), unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("browser: open %s: %w", filepath.Dir(path), err)
	}
	defer func() { _ = unix.Close(parent) }()
	fd, err := unix.Openat(parent, filepath.Base(path), unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("browser: open %s: %w", path, err)
	}
	defer func() { _ = unix.Close(fd) }()
	if err := unix.Fchown(fd, uid, gid); err != nil {
		return fmt.Errorf("browser: chown %s: %w", path, err)
	}
	if err := unix.Fchmod(fd, mode); err != nil {
		return fmt.Errorf("browser: chmod %s: %w", path, err)
	}
	return nil
}

// profileOwner is the user browser and its group, which own the profile.
func profileOwner() (uid, gid int, err error) { return lookupUser(BrowserUser) }

// asUser runs f with the file system uid and gid of a user, on a locked
// thread, so what f makes is checked and owned as that user. -1 runs f as is. A thread whose ids cannot be set back is not
// unlocked, so the runtime ends it.
func asUser(uid, gid int, f func() error) error {
	if uid < 0 || gid < 0 {
		return f()
	}
	runtime.LockOSThread()
	oldGID, _ := unix.SetfsgidRetGid(gid)
	oldUID, _ := unix.SetfsuidRetUid(uid)
	err := f()
	_, _ = unix.SetfsuidRetUid(oldUID)
	_, _ = unix.SetfsgidRetGid(oldGID)
	if cur, _ := unix.SetfsuidRetUid(-1); cur != oldUID {
		return errors.Join(err, errors.New("browser: the file system uid did not come back"))
	}
	if cur, _ := unix.SetfsgidRetGid(-1); cur != oldGID {
		return errors.Join(err, errors.New("browser: the file system gid did not come back"))
	}
	runtime.UnlockOSThread()
	return err
}

// runRoot runs a program as root with a fixed PATH; certutil comes from
// libnss3-tools.
func runRoot(ctx context.Context, stdin []byte, name string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdin = bytes.NewReader(stdin)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C.UTF-8"}
	cmd.Dir = "/"
	return cmd.CombinedOutput()
}
