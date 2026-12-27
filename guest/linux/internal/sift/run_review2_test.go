package sift

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

// No wrapper in any position; only the program, or the forms the rules know.
func TestRewriteNoWrappers(t *testing.T) {
	for _, c := range []string{
		"env go test ./...", "env FOO=1 go test", "nice go test", "nice -n 5 go test", "time go test",
		"timeout 5 go test", "uv run pytest", `nice env -S "rm -rf x" find .`, `env env -S "rm -rf x" find .`,
		"command go test", "exec go test", "nohup go test", "stdbuf -o0 go test", "FOO=1 env go test",
		"npx --yes tsc", "pnpm exec --x tsc", "yarn tsc", "bundle exec rg x",
	} {
		if got, ok := Rewrite(c); ok {
			t.Errorf("%q rewritten to %q", c, got)
		}
	}
	for _, c := range []string{"python -m pytest -q", "python3 -m pytest", "npx tsc --noEmit", "pnpm exec tsc", "FOO=1 go test ./...", "python -m pip install x"} {
		if _, ok := Rewrite(c); !ok {
			t.Errorf("%q not rewritten", c)
		}
	}
}

// The option check reads past `--`.
func TestRewriteOptionsAfterDoubleDash(t *testing.T) {
	for _, c := range []string{
		"go test -run -- -exec ./x .", "rg -e -- --hostname-bin=./evil .", "git pull -X -- --upload-pack=./evil",
		"find . -- -delete", "cargo test -- --config x",
	} {
		if got, ok := Rewrite(c); ok {
			t.Errorf("%q rewritten to %q", c, got)
		}
	}
}

// A TERM sent to run alone reaches the program only when the wait for the group has
// passed; a signal that comes before the program starts is handled after the start.
func TestRunPassesTermAfterTheWait(t *testing.T) {
	dir := t.TempDir()
	ready, got := filepath.Join(dir, "ready"), filepath.Join(dir, "got")
	release := make(chan time.Time)
	asked := make(chan struct{}, 4)
	o := RunOptions{After: func(d time.Duration) <-chan time.Time {
		if d == passOnDelay {
			asked <- struct{}{}
			return release
		}
		return fired()
	}}
	done := make(chan int, 1)
	go func() {
		code, _, _ := runIt(t, o, "--", "sh", "-c", "trap 'touch "+got+"; exit 5' TERM; touch "+ready+"; i=0; while [ $i -lt 1200 ]; do i=$((i+1)); sleep 0.05; done")
		done <- code
	}()
	for {
		if _, err := os.Stat(ready); err == nil {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	_ = syscall.Kill(os.Getpid(), syscall.SIGTERM)
	select {
	case <-asked:
	case code := <-done:
		t.Fatalf("the TERM was passed on at once: status %d", code)
	}
	if _, err := os.Stat(got); err == nil {
		t.Fatal("the program got the TERM before the wait")
	}
	close(release)
	if code := <-done; code != 5 {
		t.Fatalf("status %d", code)
	}
}

func TestRunCatchesASignalBeforeTheStart(t *testing.T) {
	t.Cleanup(func() { beforeStart = nil })
	beforeStart = func() { _ = syscall.Kill(os.Getpid(), syscall.SIGTERM) }
	o := RunOptions{After: func(time.Duration) <-chan time.Time { return fired() }}
	code, _, _ := runIt(t, o, "--", "sh", "-c", "sleep 30")
	if code != 128+int(syscall.SIGTERM) {
		t.Fatalf("status %d", code)
	}
}
