package provision

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// capture collects a step's output.
type capture struct {
	mu     sync.Mutex
	chunks []chunk
}

type chunk struct {
	stream proto.Stream
	data   string
}

func (c *capture) out(stream proto.Stream, data []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.chunks = append(c.chunks, chunk{stream, string(data)})
}

func (c *capture) text(stream proto.Stream) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	var b strings.Builder
	for _, ch := range c.chunks {
		if ch.stream == stream {
			b.WriteString(ch.data)
		}
	}
	return b.String()
}

func newRunner(t *testing.T) *Runner {
	t.Helper()
	dir := t.TempDir()
	home := filepath.Join(dir, "root")
	if err := os.Mkdir(home, 0o700); err != nil {
		t.Fatal(err)
	}
	return &Runner{Dir: home, ScriptDir: filepath.Join(dir, "var/lib/aviary/steps"), Grace: 500 * time.Millisecond}
}

func step(index int64, script string, timeout time.Duration) proto.ProvisionStep {
	return proto.ProvisionStep{Index: index, Name: "test step", Script: script, TimeoutMs: timeout.Milliseconds()}
}

func TestStepStreamsBothOutputs(t *testing.T) {
	r := newRunner(t)
	var c capture
	res := r.Run(context.Background(), step(0, "echo out\necho err >&2\n", time.Minute), nil, c.out)
	if res.ExitCode != 0 || res.TimedOut || res.Cancelled {
		t.Fatalf("result %+v", res)
	}
	if got := c.text(proto.StreamStdout); got != "out\n" {
		t.Errorf("stdout %q", got)
	}
	if got := c.text(proto.StreamStderr); got != "err\n" {
		t.Errorf("stderr %q", got)
	}
	sr := res.StepResult(0, 7)
	if sr.Index != 0 || sr.ExitCode != 0 || sr.DurationMs < 0 || sr.LastEventSequence != 7 {
		t.Errorf("stepResult %+v", sr)
	}
	if err := sr.Validate(); err != nil {
		t.Error(err)
	}
}

func TestStepOutputKeepsItsOrder(t *testing.T) {
	r := newRunner(t)
	var c capture
	res := r.Run(context.Background(), step(1, "for i in $(seq 1 5000); do echo \"line $i\"; done\n", time.Minute), nil, c.out)
	if res.ExitCode != 0 {
		t.Fatalf("result %+v", res)
	}
	var want strings.Builder
	for i := 1; i <= 5000; i++ {
		fmt.Fprintf(&want, "line %d\n", i)
	}
	if got := c.text(proto.StreamStdout); got != want.String() {
		t.Fatalf("stdout out of order or incomplete: %d bytes, want %d", len(got), want.Len())
	}
	for _, ch := range c.chunks {
		if len(ch.data) == 0 || len(ch.data) > proto.StepOutputBytes {
			t.Fatalf("chunk of %d bytes", len(ch.data))
		}
	}
}

func TestShellOptions(t *testing.T) {
	cases := []struct {
		name, script, absent string
		code                 int
	}{
		{"exit code", "exit 7\n", "", 7},
		{"errexit", "false\necho reached\n", "reached", 1},
		{"nounset", "echo \"$AVIARY_NOT_SET\"\necho reached\n", "reached", 1},
		{"pipefail", "false | true\necho reached\n", "reached", 1},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := newRunner(t)
			var c capture
			res := r.Run(context.Background(), step(2, tc.script, time.Minute), nil, c.out)
			if res.ExitCode != tc.code {
				t.Fatalf("exit %d, want %d", res.ExitCode, tc.code)
			}
			if tc.absent != "" && strings.Contains(c.text(proto.StreamStdout), tc.absent) {
				t.Fatalf("the script went on after a failure")
			}
		})
	}
}

func TestStepRunsInItsFolderWithTheBuildEnvironment(t *testing.T) {
	t.Setenv("AVIARY_GUEST_OWN", "leaked")
	r := newRunner(t)
	var c capture
	script := "pwd -P\necho \"$HOME|$USER|$PATH\"\necho \"${STEP_VALUE}\"\necho \"${AVIARY_GUEST_OWN:-absent}\"\n"
	res := r.Run(context.Background(), step(3, script, time.Minute), map[string]string{"STEP_VALUE": "from build", "HOME": "/root"}, c.out)
	if res.ExitCode != 0 {
		t.Fatalf("result %+v, stderr %q", res, c.text(proto.StreamStderr))
	}
	dir, err := filepath.EvalSymlinks(r.Dir)
	if err != nil {
		t.Fatal(err)
	}
	want := dir + "\n/root|root|" + BaseEnvironment["PATH"] + "\nfrom build\nabsent\n"
	if got := c.text(proto.StreamStdout); got != want {
		t.Fatalf("stdout %q, want %q", got, want)
	}
}

func TestEnvironmentBuildOverridesBase(t *testing.T) {
	r := &Runner{Dir: "/root"}
	env := r.Environment(map[string]string{"PATH": "/opt/bin", "A": "1"})
	joined := strings.Join(env, "\n")
	if !strings.Contains(joined, "PATH=/opt/bin") || strings.Contains(joined, "PATH=/usr/local/sbin") {
		t.Fatalf("PATH not replaced: %v", env)
	}
	if !strings.Contains(joined, "A=1") || !strings.Contains(joined, "PWD=/root") || !strings.Contains(joined, "HOME=/root") {
		t.Fatalf("environment %v", env)
	}
	for i := 1; i < len(env); i++ {
		if env[i-1] > env[i] {
			t.Fatalf("not sorted: %v", env)
		}
	}
}

// readPIDs reads the process ids a script wrote, one per line.
func readPIDs(t *testing.T, path string) []int {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var pids []int
	for _, f := range strings.Fields(string(b)) {
		n, err := strconv.Atoi(f)
		if err != nil {
			t.Fatal(err)
		}
		pids = append(pids, n)
	}
	return pids
}

// waitGone waits until none of the processes exists any more.
func waitGone(t *testing.T, pids []int) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for _, pid := range pids {
		for syscall.Kill(pid, 0) == nil {
			if time.Now().After(deadline) {
				t.Fatalf("process %d still runs", pid)
			}
			time.Sleep(20 * time.Millisecond)
		}
	}
}

func TestTimeoutKillsTheProcessTree(t *testing.T) {
	r := newRunner(t)
	pids := filepath.Join(t.TempDir(), "pids")
	script := `sleep 300 &
echo $! >> "$PIDS"
( sleep 300 & echo $! >> "$PIDS"; wait ) &
echo $! >> "$PIDS"
echo $$ >> "$PIDS"
echo started
sleep 300
`
	var c capture
	start := time.Now()
	res := r.Run(context.Background(), step(4, script, 500*time.Millisecond), map[string]string{"PIDS": pids}, c.out)
	elapsed := time.Since(start)
	if !res.TimedOut || res.ExitCode != Killed {
		t.Fatalf("result %+v", res)
	}
	if elapsed > 10*time.Second {
		t.Fatalf("the step took %v", elapsed)
	}
	if res.Duration < 500*time.Millisecond {
		t.Fatalf("duration %v is shorter than the timeout", res.Duration)
	}
	got := readPIDs(t, pids)
	if len(got) != 4 {
		t.Fatalf("pids %v", got)
	}
	waitGone(t, got)
	if !strings.Contains(c.text(proto.StreamStdout), "started") {
		t.Errorf("stdout %q", c.text(proto.StreamStdout))
	}
	if !strings.Contains(c.text(proto.StreamStderr), "timed out") {
		t.Errorf("stderr %q has no timeout note", c.text(proto.StreamStderr))
	}
	if sr := res.StepResult(4, 0); sr.ExitCode != -1 || sr.Validate() != nil {
		t.Errorf("stepResult %+v", sr)
	}
}

func TestCancelKillsTheStep(t *testing.T) {
	r := newRunner(t)
	pids := filepath.Join(t.TempDir(), "pids")
	ctx, cancel := context.WithCancel(context.Background())
	var c capture
	go func() {
		time.Sleep(300 * time.Millisecond)
		cancel()
	}()
	res := r.Run(ctx, step(5, "sleep 300 &\necho $! >> \"$PIDS\"\nsleep 300\n", time.Hour), map[string]string{"PIDS": pids}, c.out)
	if !res.Cancelled || res.ExitCode != Killed {
		t.Fatalf("result %+v", res)
	}
	waitGone(t, readPIDs(t, pids))
}

func TestLeftoverProcessesAreKilledAfterTheStep(t *testing.T) {
	r := newRunner(t)
	pids := filepath.Join(t.TempDir(), "pids")
	var c capture
	start := time.Now()
	res := r.Run(context.Background(), step(6, "sleep 300 &\necho $! >> \"$PIDS\"\nexit 0\n", time.Minute), map[string]string{"PIDS": pids}, c.out)
	if res.ExitCode != 0 {
		t.Fatalf("result %+v", res)
	}
	if time.Since(start) > 5*time.Second {
		t.Fatal("the leftover process held the step open")
	}
	waitGone(t, readPIDs(t, pids))
}

func TestOutputHeldByAnEscapedProcessEndsAfterTheGrace(t *testing.T) {
	if _, err := os.Stat("/usr/bin/perl"); err != nil {
		t.Skip("needs perl for setsid")
	}
	r := newRunner(t)
	pids := filepath.Join(t.TempDir(), "pids")
	// The child leaves the process group, so the group kill misses it, and it
	// keeps the output open.
	script := `perl -e 'use POSIX; if (fork() == 0) { POSIX::setsid(); open(F, ">>", $ENV{PIDS}); print F "$$\n"; close(F); sleep 300; exit 0 } sleep 1; exit 0'` + "\n"
	var c capture
	start := time.Now()
	res := r.Run(context.Background(), step(7, script, time.Minute), map[string]string{"PIDS": pids}, c.out)
	if res.ExitCode != 0 {
		t.Fatalf("result %+v, stderr %q", res, c.text(proto.StreamStderr))
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Fatalf("the step took %v", d)
	}
	for _, pid := range readPIDs(t, pids) {
		_ = syscall.Kill(pid, syscall.SIGKILL)
	}
}

func TestLargeScriptRuns(t *testing.T) {
	r := newRunner(t)
	var b bytes.Buffer
	b.WriteString(": '")
	b.Write(bytes.Repeat([]byte("x"), 300*1024))
	b.WriteString("'\necho done\n")
	var c capture
	res := r.Run(context.Background(), step(8, b.String(), time.Minute), nil, c.out)
	if res.ExitCode != 0 || c.text(proto.StreamStdout) != "done\n" {
		t.Fatalf("result %+v, stdout %q, stderr %q", res, c.text(proto.StreamStdout), c.text(proto.StreamStderr))
	}
}

func TestScriptFileIsPrivateAndRemoved(t *testing.T) {
	r := newRunner(t)
	var c capture
	res := r.Run(context.Background(), step(9, "stat -f %Lp \"$0\" 2>/dev/null || stat -c %a \"$0\"\n", time.Minute), nil, c.out)
	if res.ExitCode != 0 {
		t.Fatalf("result %+v, stderr %q", res, c.text(proto.StreamStderr))
	}
	if got := strings.TrimSpace(c.text(proto.StreamStdout)); got != "600" {
		t.Errorf("script mode %q", got)
	}
	info, err := os.Stat(r.ScriptDir)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o700 {
		t.Errorf("script folder mode %o", info.Mode().Perm())
	}
	entries, err := os.ReadDir(r.ScriptDir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Errorf("script left behind: %v", entries)
	}
}

func TestStepThatCannotStart(t *testing.T) {
	r := newRunner(t)
	r.Shell = filepath.Join(t.TempDir(), "no-such-shell")
	var c capture
	res := r.Run(context.Background(), step(10, "true\n", time.Minute), nil, c.out)
	if res.ExitCode != CannotStart {
		t.Fatalf("exit %d", res.ExitCode)
	}
	if !strings.Contains(c.text(proto.StreamStderr), "could not start") {
		t.Errorf("stderr %q", c.text(proto.StreamStderr))
	}
}

func TestStepEndedBySignal(t *testing.T) {
	r := newRunner(t)
	var c capture
	res := r.Run(context.Background(), step(11, "kill -KILL $$\n", time.Minute), nil, c.out)
	if res.ExitCode != Killed || res.TimedOut {
		t.Fatalf("result %+v", res)
	}
}

// R22-4: Run returns only after its last output call has returned, so the
// caller's stepResult can name the step's last event. A call still running
// when the grace ends holds Run back, and no call comes after Run returned.
func TestRunReturnsAfterTheLastOutputCall(t *testing.T) {
	r := newRunner(t)
	r.Grace = 50 * time.Millisecond
	entered := make(chan struct{})
	release := make(chan struct{})
	var mu sync.Mutex
	returned := false
	lateCall := false
	out := func(proto.Stream, []byte) {
		mu.Lock()
		if returned {
			lateCall = true
		}
		mu.Unlock()
		select {
		case entered <- struct{}{}:
			<-release
		default:
		}
	}
	ran := make(chan Result, 1)
	go func() {
		res := r.Run(context.Background(), step(0, "echo held\n", time.Minute), nil, out)
		mu.Lock()
		returned = true
		mu.Unlock()
		ran <- res
	}()
	select {
	case <-entered:
	case <-time.After(10 * time.Second):
		t.Fatal("no output call")
	}
	// Well past the step's end and both graces.
	select {
	case res := <-ran:
		t.Fatalf("Run returned %+v while an output call was still running", res)
	case <-time.After(500 * time.Millisecond):
	}
	close(release)
	select {
	case res := <-ran:
		if res.ExitCode != 0 {
			t.Errorf("result %+v", res)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("Run did not return after the output call returned")
	}
	mu.Lock()
	defer mu.Unlock()
	if lateCall {
		t.Error("an output call came after Run returned")
	}
}
