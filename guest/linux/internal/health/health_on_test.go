//go:build aviary_health

package health

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type collector struct {
	mu sync.Mutex
	rs []Report
}

func (c *collector) Report(r Report) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.rs = append(c.rs, r)
}

func (c *collector) all() []Report {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]Report(nil), c.rs...)
}

func (c *collector) waitFor(t *testing.T, n int) []Report {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if rs := c.all(); len(rs) >= n {
			return rs
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("waited for %d reports, have %v", n, c.all())
	return nil
}

func setup(t *testing.T) (root, lib string) {
	root = t.TempDir()
	lib = filepath.Join(root, "usr/lib/libc.so.6")
	if err := os.MkdirAll(filepath.Dir(lib), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(lib, []byte("good"), 0o644); err != nil {
		t.Fatal(err)
	}
	return root, lib
}

func start(t *testing.T, root string, kernel io.Reader, c *collector) func() {
	t.Helper()
	stop, err := Start(context.Background(), Config{
		Root:     root,
		Files:    []string{"/usr/lib/libc.so.6", "/usr/lib/missing.so"},
		Interval: 10 * time.Millisecond,
		Kernel:   kernel,
		Reporter: c,
	})
	if err != nil {
		t.Fatal(err)
	}
	return stop
}

func TestEnabled(t *testing.T) {
	if !Enabled {
		t.Fatal("Enabled is false with the tag")
	}
}

func TestCleanFilesGiveNoReport(t *testing.T) {
	root, _ := setup(t)
	c := &collector{}
	stop := start(t, root, strings.NewReader(""), c)
	time.Sleep(80 * time.Millisecond)
	stop()
	if rs := c.all(); len(rs) != 0 {
		t.Fatalf("reports %v", rs)
	}
}

func TestChangedFileIsReportedOnce(t *testing.T) {
	root, lib := setup(t)
	c := &collector{}
	stop := start(t, root, strings.NewReader(""), c)
	defer stop()
	if err := os.WriteFile(lib, []byte("bad!"), 0o644); err != nil {
		t.Fatal(err)
	}
	c.waitFor(t, 1)
	time.Sleep(80 * time.Millisecond) // several more checks
	rs := c.all()
	if len(rs) != 1 || rs[0].Kind != KindChecksum || !strings.HasPrefix(rs[0].Detail, "/usr/lib/libc.so.6: sha256 changed") {
		t.Fatalf("reports %v", rs)
	}
}

func TestChangeBackAndAgainIsReportedAgain(t *testing.T) {
	root, lib := setup(t)
	c := &collector{}
	stop := start(t, root, strings.NewReader(""), c)
	defer stop()
	write := func(s string) {
		if err := os.WriteFile(lib, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("bad1")
	c.waitFor(t, 1)
	write("bad2") // a different corruption
	c.waitFor(t, 2)
}

func TestRemovedFileIsReported(t *testing.T) {
	root, lib := setup(t)
	c := &collector{}
	stop := start(t, root, strings.NewReader(""), c)
	defer stop()
	if err := os.Remove(lib); err != nil {
		t.Fatal(err)
	}
	rs := c.waitFor(t, 1)
	if !strings.Contains(rs[0].Detail, "unreadable") {
		t.Fatalf("report %v", rs[0])
	}
}

func TestKernelFaultIsReported(t *testing.T) {
	root, _ := setup(t)
	c := &collector{}
	pr, pw := io.Pipe()
	stop := start(t, root, pr, c)
	defer stop()
	lines := "6,1,100,-;usb 1-1: new device\n" +
		" SUBSYSTEM=usb\n" +
		"2,2,200,-;Internal error: Oops: 96000005 [#1] SMP\n" +
		"6,3,300,-;myprog[42]: unhandled signal 4 (Illegal instruction)\n"
	if _, err := io.WriteString(pw, lines); err != nil {
		t.Fatal(err)
	}
	rs := c.waitFor(t, 2)
	if len(rs) != 2 || rs[0].Kind != KindKernel || !strings.Contains(rs[0].Detail, "Oops") ||
		!strings.Contains(rs[1].Detail, "Illegal instruction") {
		t.Fatalf("reports %v", rs)
	}
}

func TestStopClosesKernelStream(t *testing.T) {
	root, _ := setup(t)
	pr, pw := io.Pipe()
	stop := start(t, root, pr, &collector{})
	stop()
	if _, err := pw.Write([]byte("x\n")); err == nil {
		t.Fatal("the kernel stream was left open")
	}
}

func TestStartErrors(t *testing.T) {
	root := t.TempDir()
	if _, err := Start(context.Background(), Config{Root: root, Kernel: strings.NewReader("")}); err == nil {
		t.Fatal("want an error without a reporter")
	}
	_, err := Start(context.Background(), Config{
		Root: root, Files: []string{"/nothing"}, Kernel: strings.NewReader(""), Reporter: &collector{},
	})
	if err == nil {
		t.Fatal("want an error when no file exists")
	}
}
