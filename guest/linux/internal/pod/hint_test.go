package pod

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

func probes(folder string) string {
	return map[int]string{0: "started", 1: "-", 2: "?"}[Probe(folder, "started", io.Discard)] + " " +
		map[int]string{0: "ready", 1: "-", 2: "?"}[Probe(folder, "ready", io.Discard)]
}

func TestTheHintForTheKubelet(t *testing.T) {
	var state string
	p := startPod(t, &fakeMachine{}, func(c *Config) { state = c.State })
	k := p.keeper.greet()
	eventually(t, "started", func() bool { return probes(state) == "started -" })
	k.configure()
	if got := probes(state); got != "started -" {
		t.Errorf("before a program: %s", got)
	}
	k.send(shell(link.MainExec, "sleep 60"))
	want[link.Started](k)
	eventually(t, "ready", func() bool { return probes(state) == "started ready" })
	k.send(link.Stop{GraceSeconds: 1})
	want[link.Exited](k)
	eventually(t, "the end", func() bool { return probes(state) == "started -" })
	if Probe(state, "other", io.Discard) != 2 {
		t.Error("another word")
	}
}

// The program of the run cannot make the probe say what is not so: it owns no file of root. Here the files have the
// right owner, so that each other sign counts by itself.
func TestAHintThatIsNotTheGuests(t *testing.T) {
	good := phaseReady.line()
	put := func(path, content string) {
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for name, c := range map[string]struct {
		make func(folder, path string)
		want int
	}{
		"the guest's":               {func(_, path string) { put(path, good) }, 0},
		"none":                      {func(string, string) {}, 1},
		"a link":                    {func(f, path string) { put(f+"/x", good); _ = os.Symlink(f+"/x", path) }, 1},
		"a second name of a file":   {func(f, path string) { put(f+"/x", good); _ = os.Link(f+"/x", path) }, 1},
		"one that others can write": {func(_, path string) { put(path, good); _ = os.Chmod(path, 0o666) }, 1}, //nolint:gosec // the point
		"a pipe":                    {func(_, path string) { _ = syscall.Mkfifo(path, 0o600) }, 1},
		"a folder":                  {func(_, path string) { _ = os.Mkdir(path, 0o700) }, 1},
		"more than the line":        {func(_, path string) { put(path, good+"x") }, 1},
	} {
		folder := t.TempDir()
		c.make(folder, filepath.Join(folder, hintFile))
		done := make(chan int, 1)
		go func() { done <- Probe(folder, "ready", io.Discard) }()
		select {
		case got := <-done:
			if got != c.want {
				t.Errorf("%s: %d", name, got)
			}
		case <-time.After(patience):
			t.Fatalf("%s: it hangs", name)
		}
	}
}

// The time that a program goes on without its keeper is the keeper's to say.
func TestAProgramWithoutItsKeeper(t *testing.T) {
	m := &fakeMachine{}
	p := startPod(t, m, nil)
	// The guest of the test has the limit of the link itself, a minute, which is more than this test waits.
	k := p.keeper.greet()
	k.send(link.Configure{MAC: "02:00:00:00:00:01", ResumeSeconds: 1})
	want[link.Configured](k)
	k.send(shell(link.MainExec, "sleep 60"))
	want[link.Started](k)
	p.mu.Lock()
	p.closed = true
	p.mu.Unlock()
	begun := time.Now()
	p.cut(0)
	ctx, cancel := context.WithTimeout(context.Background(), patience)
	defer cancel()
	for {
		m.mu.Lock()
		left := len(m.procs)
		m.mu.Unlock()
		if left == 0 {
			break
		}
		if ctx.Err() != nil {
			t.Fatal("the program goes on without its keeper")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if d := time.Since(begun); d < 900*time.Millisecond {
		t.Errorf("a short break ended the program after %v", d)
	}
}
