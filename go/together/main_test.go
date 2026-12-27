package together

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// This program is also two of the processes of a test: the stand-in guest, and the keeper on a system that has no
// named sockets that keep frames apart (every Mac). A role in the environment says which.
const roleName = "AVIARY_TOGETHER_ROLE"

// programsName names a folder with the programs, for a system without Go.
const programsName = "AVIARY_TOGETHER_PROGRAMS"

func TestMain(m *testing.M) {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
	var err error
	switch os.Getenv(roleName) {
	case "keeper":
		err = keeperRole(ctx, os.Args[1], os.Args[2])
	case "guest":
		err = guestRole(ctx, os.Args[1])
	default:
		code := m.Run()
		if folder, err := build(); err == nil && folder != os.Getenv(programsName) {
			_ = os.RemoveAll(folder)
		}
		os.Exit(code)
	}
	stop()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(0)
}

// build makes the real programs. av-injector is the one whose way out is a stand-in server inside it, so that a
// test needs no internet: nothing of its decisions is another (gateway/internal/standin).
var build = sync.OnceValues(func() (string, error) {
	if folder := os.Getenv(programsName); folder != "" {
		return folder, nil
	}
	folder, err := os.MkdirTemp("", "together-")
	if err != nil {
		return "", err
	}
	for _, p := range []struct{ in, what, tags string }{
		{"../../gateway", "av-netstack", ""}, {"../../gateway", "av-proxy", ""}, {"../../gateway", "av-injector", "aviary_standin"},
		{"../core", "aviary-core", ""}, {"../keeper", "aviary-keeper", ""}, {"../client", "aviary-run", ""}, {"../client", "av-remote", ""},
	} {
		c := exec.Command("go", "build", "-tags", p.tags, "-o", folder, "./cmd/"+p.what)
		c.Dir, c.Env = p.in, append(os.Environ(), "GOWORK=off", "CGO_ENABLED=0")
		if out, err := c.CombinedOutput(); err != nil {
			return folder, fmt.Errorf("%s: %w: %s", p.what, err, out)
		}
	}
	return folder, nil
})

func program(t *testing.T, name string) string {
	t.Helper()
	folder, err := build()
	if err != nil {
		t.Fatal(err)
	}
	return filepath.Join(folder, name)
}

// process is a program that runs. Its error output is kept.
type process struct {
	t    *testing.T
	name string
	cmd  *exec.Cmd
	log  *text
	done chan struct{}
}

type text struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (w *text) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.b.Write(p)
}

func (w *text) String() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.b.String()
}

func start(t *testing.T, name string, cmd *exec.Cmd) *process {
	t.Helper()
	p := &process{t: t, name: name, cmd: cmd, log: &text{}, done: make(chan struct{})}
	cmd.Stdout, cmd.Stderr = p.log, p.log
	cmd.WaitDelay = 5 * time.Second
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	for _, f := range cmd.ExtraFiles {
		_ = f.Close()
	}
	go func() { _ = cmd.Wait(); close(p.done) }()
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		<-p.done
		if t.Failed() {
			t.Logf("%s said:\n%s", name, tail(p.log.String()))
		}
	})
	return p
}

func tail(s string) string { return s[max(0, len(s)-6000):] }

func (p *process) signal(s os.Signal) {
	p.t.Helper()
	if err := p.cmd.Process.Signal(s); err != nil {
		p.t.Fatalf("%s: %v", p.name, err)
	}
}

// ends waits for the end and gives the exit status, -1 after a signal. The limit only keeps a fault from hanging.
func (p *process) ends() int {
	p.t.Helper()
	select {
	case <-p.done:
	case <-time.After(2 * time.Minute):
		p.t.Fatalf("%s does not end", p.name)
	}
	return p.cmd.ProcessState.ExitCode()
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for limit := time.Now().Add(2 * time.Minute); !is(); time.Sleep(50 * time.Millisecond) {
		if time.Now().After(limit) {
			t.Fatalf("it did not come: %s", what)
		}
	}
}

func must[T any](t *testing.T) func(T, error) T {
	return func(v T, err error) T {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
}

func read(t *testing.T, path string) string {
	t.Helper()
	return string(must[[]byte](t)(os.ReadFile(path)))
}

func write(t *testing.T, path string, content []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, content, 0o600); err != nil {
		t.Fatal(err)
	}
}

func asJSON(t *testing.T, v any) []byte { t.Helper(); return must[[]byte](t)(json.Marshal(v)) }

// nowhere says that none of the secrets is in a file below the folders, in the output of a process or in the list of all
// processes with their arguments. allowed are the files that hold a secret by right.
func nowhere(t *testing.T, secrets map[string][]string, folders []string, processes []*process, allowed ...string) {
	t.Helper()
	for _, found := range search(t, secrets, folders, processes, allowed...) {
		t.Error(found)
	}
}

func search(t *testing.T, secrets map[string][]string, folders []string, processes []*process, allowed ...string) (found []string) {
	t.Helper()
	places := map[string]string{"the list of processes": string(must[[]byte](t)(exec.Command("ps", "-axww", "-o", "args").Output()))}
	for _, p := range processes {
		places["the output of "+p.name] = p.log.String()
	}
	for _, folder := range folders {
		if err := filepath.WalkDir(folder, func(path string, d os.DirEntry, err error) error {
			if err != nil || !d.Type().IsRegular() {
				return err
			}
			for _, a := range allowed {
				if path == a || strings.HasPrefix(path, a+"/") {
					return nil
				}
			}
			b, err := os.ReadFile(path)
			places[path] = string(b)
			return err
		}); err != nil {
			t.Fatal(err)
		}
	}
	for place, content := range places {
		for name, forms := range secrets {
			for _, form := range forms {
				if len(form) < 16 {
					t.Fatalf("%s is too short to look for", name)
				}
				if strings.Contains(content, form) {
					found = append(found, place+" has "+name) // never the value
				}
			}
		}
	}
	return found
}

// The search itself: it must find what is there.
func TestTheSearchFindsASecret(t *testing.T) {
	const secret = "c2VjcmV0IG9mIGEgdGVzdA"
	folder := t.TempDir()
	write(t, folder+"/a/log", []byte("x "+secret+" y"))
	p := start(t, "a program", exec.Command("/bin/sh", "-c", "echo "+secret+"; sleep 60"))
	eventually(t, "the output", func() bool { return p.log.String() != "" })
	secrets := map[string][]string{"it": {secret}}
	if found := search(t, secrets, []string{folder}, []*process{p}); len(found) != 3 {
		t.Errorf("%q", found)
	}
	if found := search(t, secrets, []string{folder}, nil, folder+"/a/log"); len(found) != 1 {
		t.Errorf("a file that may have it: %q", found)
	}
}
