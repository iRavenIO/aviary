// Package provision runs the build steps of a build VM (spec 14.5): each
// provisionStep runs its script with /bin/bash -euo pipefail as root in
// /root, with the build's environment, and streams its output. The step's
// timeout kills its whole process group.
package provision

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Defaults of a Runner (spec 14.5).
const (
	// Shell runs every script, with the options of ShellOptions.
	Shell = "/bin/bash"
	// Dir is the folder a step starts in: root's home.
	Dir = "/root"
	// ScriptDir holds a step's script while it runs. It is under the guest's
	// state folder, which cleanImage deletes (spec 8.4 step 7).
	//
	// Spec is silent: how the script reaches bash. It is written to a file
	// and bash reads that file. Linux limits one argument to 128 KiB with
	// its closing NUL, one byte less than the longest script
	// (proto.ScriptBytes), so "bash -c" cannot carry it, and standard input
	// stays free for the script's own commands.
	ScriptDir = "/var/lib/aviary/steps"
	// OutputGrace is how long a step's output may still arrive after its
	// process group was killed. A process that left the group (setsid) can
	// hold the output open; after this time the guest stops reading.
	// Spec is silent on the value.
	OutputGrace = 2 * time.Second
	// CannotStart is the exit code of a step whose shell could not start.
	// Spec is silent: 127 is the code a shell gives for a command it cannot
	// run.
	CannotStart = 127
	// Killed is the exit code of a step ended by a signal or its timeout
	// (proto.StepResult).
	Killed = -1
	// readChunk is the most bytes one output event carries. It is below
	// proto.StepOutputBytes.
	readChunk = 32 * 1024
)

// ShellOptions are the options of spec 14.5: stop at the first failing
// command, refuse unset variables, and fail a pipeline when any part fails.
var ShellOptions = []string{"-euo", "pipefail"}

// BaseEnvironment is the environment of every step before the build's own.
// The guest's own environment is not passed on.
//
// Spec is silent: the base environment. It is what a root login shell on
// Ubuntu has.
var BaseEnvironment = map[string]string{
	"HOME":    "/root",
	"USER":    "root",
	"LOGNAME": "root",
	"SHELL":   "/bin/bash",
	"PATH":    "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
	"LANG":    "C.UTF-8",
}

// Output receives a step's output in the order it was read. Calls never
// overlap. Data is only valid during the call.
type Output func(stream proto.Stream, data []byte)

// Runner runs build steps. The zero value uses the defaults above.
type Runner struct {
	// Shell is the shell. Empty means Shell.
	Shell string
	// Dir is the working folder. Empty means Dir.
	Dir string
	// ScriptDir holds the scripts. Empty means ScriptDir.
	ScriptDir string
	// Base is the environment under the build's. Nil means BaseEnvironment.
	Base map[string]string
	// Grace is how long output may arrive after the process group was
	// killed. Zero means OutputGrace.
	Grace time.Duration
}

// Result is how a step ended.
type Result struct {
	// ExitCode is the shell's exit code, Killed or CannotStart.
	ExitCode int
	// Duration runs from the start to the end of the shell.
	Duration time.Duration
	// TimedOut is true when the step's timeout killed it.
	TimedOut bool
	// Cancelled is true when ctx ended the step.
	Cancelled bool
}

// StepResult is the answer to the step (spec 14.3). lastEvent is the
// sequence number of the last event sent for the step's output, or 0 when it
// wrote none (review finding R22-4).
func (r Result) StepResult(index, lastEvent int64) proto.StepResult {
	return proto.StepResult{
		Index:             index,
		ExitCode:          int64(r.ExitCode),
		DurationMs:        r.Duration.Milliseconds(),
		LastEventSequence: lastEvent,
	}
}

func (r *Runner) shell() string {
	if r.Shell != "" {
		return r.Shell
	}
	return Shell
}

func (r *Runner) dir() string {
	if r.Dir != "" {
		return r.Dir
	}
	return Dir
}

func (r *Runner) scriptDir() string {
	if r.ScriptDir != "" {
		return r.ScriptDir
	}
	return ScriptDir
}

func (r *Runner) grace() time.Duration {
	if r.Grace > 0 {
		return r.Grace
	}
	return OutputGrace
}

// Environment returns the step's environment: the base, then the build's
// values over it, then PWD, sorted by name.
func (r *Runner) Environment(build map[string]string) []string {
	base := r.Base
	if base == nil {
		base = BaseEnvironment
	}
	merged := make(map[string]string, len(base)+len(build)+1)
	for k, v := range base {
		merged[k] = v
	}
	for k, v := range build {
		merged[k] = v
	}
	merged["PWD"] = r.dir()
	names := make([]string, 0, len(merged))
	for k := range merged {
		names = append(names, k)
	}
	slices.Sort(names)
	env := make([]string, 0, len(names))
	for _, k := range names {
		env = append(env, k+"="+merged[k])
	}
	return env
}

// Run runs one step and returns how it ended. It never fails: a step that
// cannot start gets CannotStart, with the reason on its standard error.
//
// Run returns only after the last call of out has returned, and out is not
// called after that. The caller can then name the step's last output event
// in its stepResult (review finding R22-4).
//
// The step ends when its shell exits, when its timeout passes or when ctx
// ends. In each case every process left in its process group is killed.
// Spec is silent on processes a successful step leaves behind. They are
// killed too, so they cannot hold the output open or change the image after
// the step's result.
func (r *Runner) Run(ctx context.Context, step proto.ProvisionStep, build map[string]string, out Output) Result {
	var outMu sync.Mutex
	var done atomic.Bool
	emit := func(stream proto.Stream, data []byte) {
		if done.Load() || len(data) == 0 {
			return
		}
		outMu.Lock()
		defer outMu.Unlock()
		if !done.Load() {
			out(stream, data)
		}
	}
	note := func(format string, args ...any) {
		emit(proto.StreamStderr, []byte("aviary-guest: "+fmt.Sprintf(format, args...)+"\n"))
	}

	script, err := r.writeScript(step)
	if err != nil {
		note("step %d could not start: %v", step.Index, err)
		return Result{ExitCode: CannotStart}
	}
	defer func() { _ = os.Remove(script) }()

	stdoutR, stdoutW, err := os.Pipe()
	if err != nil {
		note("step %d could not start: %v", step.Index, err)
		return Result{ExitCode: CannotStart}
	}
	stderrR, stderrW, err := os.Pipe()
	if err != nil {
		_ = stdoutR.Close()
		_ = stdoutW.Close()
		note("step %d could not start: %v", step.Index, err)
		return Result{ExitCode: CannotStart}
	}

	args := append(slices.Clone(ShellOptions), script)
	cmd := exec.Command(r.shell(), args...)
	cmd.Dir = r.dir()
	cmd.Env = r.Environment(build)
	cmd.Stdin = nil // /dev/null
	cmd.Stdout = stdoutW
	cmd.Stderr = stderrW
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	start := time.Now()
	startErr := cmd.Start()
	// The child holds its own copies of the write ends.
	_ = stdoutW.Close()
	_ = stderrW.Close()
	if startErr != nil {
		_ = stdoutR.Close()
		_ = stderrR.Close()
		note("step %d could not start: %v", step.Index, startErr)
		return Result{ExitCode: CannotStart}
	}
	pgid := cmd.Process.Pid

	var readers sync.WaitGroup
	readers.Add(2)
	go pump(&readers, stdoutR, proto.StreamStdout, emit)
	go pump(&readers, stderrR, proto.StreamStderr, emit)

	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()

	timer := time.NewTimer(time.Duration(step.TimeoutMs) * time.Millisecond)
	defer timer.Stop()

	var res Result
	var waitErr error
	select {
	case waitErr = <-exited:
	case <-timer.C:
		res.TimedOut = true
		killGroup(pgid)
		waitErr = <-exited
	case <-ctx.Done():
		res.Cancelled = true
		killGroup(pgid)
		waitErr = <-exited
	}
	res.Duration = time.Since(start)
	killGroup(pgid)

	drained := make(chan struct{})
	go func() {
		readers.Wait()
		close(drained)
	}()
	grace := time.NewTimer(r.grace())
	select {
	case <-drained:
	case <-grace.C:
		// Closing a pipe ends a read that is waiting on it.
		_ = stdoutR.Close()
		_ = stderrR.Close()
		select {
		case <-drained:
		case <-time.After(r.grace()):
		}
	}
	grace.Stop()

	switch {
	case res.TimedOut:
		res.ExitCode = Killed
		note("step %d timed out after %d ms; its process group was killed", step.Index, step.TimeoutMs)
	case res.Cancelled:
		res.ExitCode = Killed
		note("step %d was stopped; its process group was killed", step.Index)
	default:
		res.ExitCode = exitCode(cmd)
		if waitErr != nil && res.ExitCode == 0 {
			// Wait failed for another reason than the exit status.
			res.ExitCode = Killed
		}
	}
	// A pump may still be inside out. Taking the lock waits for that call to
	// return, and emit checks done under the same lock, so no call starts
	// after it.
	outMu.Lock()
	done.Store(true)
	outMu.Unlock()
	_ = stdoutR.Close()
	_ = stderrR.Close()
	return res
}

// exitCode is the shell's exit code, or Killed when a signal ended it.
func exitCode(cmd *exec.Cmd) int {
	if cmd.ProcessState == nil {
		return Killed
	}
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return Killed
	}
	code := cmd.ProcessState.ExitCode()
	if code < 0 || code > 255 {
		return Killed
	}
	return code
}

// killGroup sends SIGKILL to every process of the group. A group that is
// already gone is not an error.
func killGroup(pgid int) {
	if pgid > 0 {
		_ = syscall.Kill(-pgid, syscall.SIGKILL)
	}
}

func pump(wg *sync.WaitGroup, r io.Reader, stream proto.Stream, emit func(proto.Stream, []byte)) {
	defer wg.Done()
	buf := make([]byte, readChunk)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			emit(stream, buf[:n])
		}
		if err != nil {
			return
		}
	}
}

// writeScript writes the step's script to a file only root can read.
func (r *Runner) writeScript(step proto.ProvisionStep) (string, error) {
	dir := r.scriptDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return "", err
	}
	path := filepath.Join(dir, "step-"+strconv.FormatInt(step.Index, 10)+".sh")
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return "", err
	}
	_, werr := io.WriteString(f, step.Script)
	cerr := f.Close()
	if werr != nil {
		_ = os.Remove(path)
		return "", werr
	}
	if cerr != nil {
		_ = os.Remove(path)
		return "", cerr
	}
	return path, nil
}
