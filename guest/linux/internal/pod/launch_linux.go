//go:build linux

package pod

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"unsafe"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
	"golang.org/x/sys/unix"
)

// The user of the program.
const (
	programUID = 1000
	programGID = 1000
)

// The descriptors of Launch beside 0, 1 and 2.
const (
	launchOrder = 3 // what to start, as JSON. Not in the arguments, which every process can read
	launchFault = 4 // why it did not start. It closes without a word when the program runs
)

// ownFile is this program, also after its file was replaced.
const ownFile = "/proc/self/exe"

// order is what Launch is told.
type order struct {
	Argv []string `json:"argv"`
	Dir  string   `json:"dir"`
	Env  []string `json:"env"`
	Root bool     `json:"root,omitempty"`
	Form string   `json:"form,omitempty"`
}

// launch starts Launch and returns once the program runs in its place.
func launch(ctx context.Context, s link.Start, stdio [3]*os.File) (*exec.Cmd, error) {
	// Go opens files close-on-exec. This is for a descriptor that came from elsewhere: the link's sockets
	// and the device must never reach a program.
	if err := run.CloseOnExecAll("/proc/self/fd"); err != nil {
		return nil, err
	}
	b, err := json.Marshal(order{s.Argv, s.Dir, s.Env, s.Root, s.Form})
	if err != nil {
		return nil, err
	}
	orderR, orderW, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	defer func() { _ = orderW.Close() }()
	faultR, faultW, err := os.Pipe()
	if err != nil {
		_ = orderR.Close()
		return nil, err
	}
	defer func() { _ = faultR.Close() }()
	cmd := &exec.Cmd{
		Path:       ownFile,
		Args:       []string{"aviary-guest", LaunchCommand},
		Env:        []string{},
		Dir:        "/",
		Stdin:      stdio[0],
		Stdout:     stdio[1],
		Stderr:     stdio[2],
		ExtraFiles: []*os.File{orderR, faultW},
		SysProcAttr: &syscall.SysProcAttr{
			Setsid:  true,
			Setctty: s.Terminal != nil, // descriptor 0
		},
	}
	err = cmd.Start()
	_, _ = orderR.Close(), faultW.Close()
	if err != nil {
		return nil, err
	}
	// A run that ends does not wait for a start that hangs, for example in a folder that does not answer.
	stop := context.AfterFunc(ctx, func() { _ = signalAs(cmd.Process.Pid, syscall.SIGKILL) })
	defer stop()
	_, werr := orderW.Write(b)
	_ = orderW.Close()
	fault, rerr := io.ReadAll(io.LimitReader(faultR, 1024))
	if werr == nil && rerr == nil && len(fault) == 0 && ctx.Err() == nil {
		return cmd, nil
	}
	_ = signalAs(cmd.Process.Pid, syscall.SIGKILL)
	_ = cmd.Wait()
	if len(fault) > 0 {
		return nil, errors.New(string(fault))
	}
	return nil, errors.Join(errors.New("the program did not start"), werr, rerr, ctx.Err())
}

// Launch gives up every right and becomes the program that descriptor 3 names. It returns only on an error.
func Launch() int {
	// Rights belong to a thread, and exec takes those of the thread that calls it.
	runtime.LockOSThread()
	unix.CloseOnExec(launchFault)
	err := become()
	_, _ = os.NewFile(launchFault, "fault").WriteString(err.Error())
	return 127
}

func become() error {
	in := os.NewFile(launchOrder, "order")
	var o order
	if err := json.NewDecoder(in).Decode(&o); err != nil || len(o.Argv) == 0 {
		return errors.New("the order of a start cannot be read")
	}
	_ = in.Close()
	// When memory runs out, the kernel should end the program and not the guest, whose end is the end of the run.
	// This is a hint and no guard: the program may write a lower value, and the kernel may choose otherwise.
	_ = os.WriteFile("/proc/self/oom_score_adj", []byte("1000"), 0)
	if o.Root {
		if err := rootOnly(); err != nil {
			return err
		}
	} else if err := giveUp(programUID, programGID); err != nil {
		return err
	}
	unix.Umask(0o022)
	// From here on with the rights of the program, so its folder and its file are only what it may use.
	if err := unix.Chdir(o.Dir); err != nil {
		return fmt.Errorf("the working folder: %w", err)
	}
	if o.Form != "" {
		if err := run.SeedHome(variable(o.Env, "HOME"), programUID, programGID, o.Env, o.Dir, o.Argv, []byte(o.Form)); err != nil {
			return fmt.Errorf("the home of the agent: %w", err)
		}
	}
	path, err := find(o.Argv[0], o.Env)
	if err != nil {
		return err
	}
	return fmt.Errorf("the program: %w", syscall.Exec(path, o.Argv, o.Env))
}

// giveUp makes the calling thread an ordinary user without any capability and without a way back, and
// checks that it is so. Last it loads the system call filter.
func giveUp(uid, gid int) error {
	// No later exec can add a right, whatever file it finds.
	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		return fmt.Errorf("no new privileges: %w", err)
	}
	for c := uintptr(0); ; c++ {
		if err := unix.Prctl(unix.PR_CAPBSET_DROP, c, 0, 0, 0); err != nil {
			// EINVAL: that was the last one. EPERM: the pod may not do this. No new privileges, above, has
			// the same effect.
			break
		}
	}
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("the ambient capabilities: %w", err)
	}
	if err := unix.Setgroups([]int{}); err != nil {
		return fmt.Errorf("the groups: %w", err)
	}
	if err := unix.Setresgid(gid, gid, gid); err != nil {
		return fmt.Errorf("the group: %w", err)
	}
	if err := unix.Setresuid(uid, uid, uid); err != nil {
		return fmt.Errorf("the user: %w", err)
	}
	head := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	var caps [2]unix.CapUserData
	if err := unix.Capset(&head, &caps[0]); err != nil {
		return fmt.Errorf("the capabilities: %w", err)
	}

	if err := unix.Capget(&head, &caps[0]); err != nil || caps != [2]unix.CapUserData{} {
		return errors.New("a capability is left")
	}
	r, e, s := unix.Getresuid()
	rg, eg, sg := unix.Getresgid()
	groups, err := unix.Getgroups()
	if r != uid || e != uid || s != uid || rg != gid || eg != gid || sg != gid || err != nil || len(groups) != 0 {
		return errors.New("another user is left")
	}
	if n, err := unix.PrctlRetInt(unix.PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0); err != nil || n != 1 {
		return errors.New("new privileges are possible")
	}
	if unix.Setresuid(0, 0, 0) == nil {
		return errors.New("the way back to root is open")
	}
	return raiseWalls(0)
}

// rootCaps is what a package manager needs, as root in a machine that is a VM of its own. NET_ADMIN, MKNOD and every
// other right of the guest program are not among them. The pod has to give each one, or the program does not start.
var rootCaps = []uintptr{
	unix.CAP_CHOWN, unix.CAP_DAC_OVERRIDE, unix.CAP_FOWNER, unix.CAP_FSETID, unix.CAP_KILL,
	unix.CAP_SETGID, unix.CAP_SETUID, unix.CAP_SETFCAP,
}

// rootOnly leaves the calling thread as root with rootCaps and no other right, now and after the exec. Root can still
// change the files of the guest program and of the tools that it runs, so the walls inside the machine do not count
// for such a run: the wall that the cluster puts around the machine does.
func rootOnly() error {
	// Under it an exec as root gives no right that the thread does not have now.
	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		return fmt.Errorf("no new privileges: %w", err)
	}
	if err := unix.Prctl(unix.PR_CAP_AMBIENT, unix.PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0); err != nil {
		return fmt.Errorf("the ambient capabilities: %w", err)
	}
	if err := unix.Setgroups([]int{}); err != nil {
		return fmt.Errorf("the groups: %w", err)
	}
	var want [2]unix.CapUserData
	for _, c := range rootCaps {
		bit := uint32(1) << (c % 32)
		want[c/32].Effective |= bit
		want[c/32].Permitted |= bit
	}
	head := unix.CapUserHeader{Version: unix.LINUX_CAPABILITY_VERSION_3}
	if err := unix.Capset(&head, &want[0]); err != nil {
		return fmt.Errorf("the capabilities: %w", err)
	}
	var has [2]unix.CapUserData
	if err := unix.Capget(&head, &has[0]); err != nil || has != want {
		return errors.New("the capabilities are not those of root in a run")
	}
	return raiseWalls(0)
}

// raiseWalls loads the system call filter of walls.go for the calling thread, or with TSYNC for all. Exec keeps
// it, every child gets it, and nothing can take it away.
func raiseWalls(flags uintptr) error {
	raw, err := wallProgram(runtime.GOARCH)
	if err != nil {
		return err
	}
	filter := make([]unix.SockFilter, len(raw))
	for i, r := range raw {
		filter[i] = unix.SockFilter{Code: r.Op, Jt: r.Jt, Jf: r.Jf, K: r.K}
	}
	p := unix.SockFprog{Len: uint16(len(filter)), Filter: &filter[0]}
	other, _, e := unix.RawSyscall(unix.SYS_SECCOMP, unix.SECCOMP_SET_MODE_FILTER, flags, uintptr(unsafe.Pointer(&p)))
	runtime.KeepAlive(filter)
	if e != 0 {
		return fmt.Errorf("the system call filter: %w", e)
	}
	if other != 0 { // with TSYNC, a thread that could not take it
		return fmt.Errorf("the system call filter: thread %d did not take it", other)
	}
	// A look at what it does, on this kernel.
	fd, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM, 0)
	if err == nil {
		_ = unix.Close(fd)
	}
	mode, merr := unix.PrctlRetInt(unix.PR_GET_SECCOMP, 0, 0, 0, 0)
	if !errors.Is(err, unix.EAFNOSUPPORT) || merr != nil || mode != unix.SECCOMP_MODE_FILTER {
		return errors.New("the system call filter does not hold")
	}
	return nil
}

// variable gives the value of a variable, empty when it is not there.
func variable(env []string, name string) string {
	for _, one := range env {
		if value, is := strings.CutPrefix(one, name+"="); is {
			return value
		}
	}
	return ""
}

// find looks for a program as a shell does, in the PATH of the program's own environment.
func find(name string, env []string) (string, error) {
	if strings.Contains(name, "/") {
		return name, nil
	}
	path := "/usr/local/bin:/usr/bin:/bin"
	for _, e := range env {
		if v, ok := strings.CutPrefix(e, "PATH="); ok {
			path = v
		}
	}
	for _, folder := range filepath.SplitList(path) {
		// An empty or relative entry would mean the working folder, which the program's files fill.
		if !filepath.IsAbs(folder) {
			continue
		}
		file := filepath.Join(folder, name)
		if fi, err := os.Stat(file); err == nil && fi.Mode().IsRegular() && unix.Access(file, unix.X_OK) == nil {
			return file, nil
		}
	}
	return "", errors.New("the program is not in the PATH")
}
