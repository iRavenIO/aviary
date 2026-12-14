package run

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// TestOpenSocketSwapAfterTheCheck is review SF-1: the agent swaps its podman
// folder for a symlink to another socket's folder after the checks. The
// connect still reaches the socket that was checked, never the swapped-in one.
// With checks by path and a connect by path, it would reach the other.
func TestOpenSocketSwapAfterTheCheck(t *testing.T) {
	checked := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("[]")) })
	other := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("[]")) })
	w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: checked.dir})
	defer w.Close()
	path, done, err := w.openSocket()
	if err != nil {
		t.Fatal(err)
	}
	defer done()
	user := filepath.Join(checked.dir, strconv.Itoa(os.Getuid()))
	if err := os.Rename(filepath.Join(user, "podman"), filepath.Join(user, "moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(other.dir, strconv.Itoa(os.Getuid()), "podman"), filepath.Join(user, "podman")); err != nil {
		t.Fatal(err)
	}
	c, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write([]byte("GET /x HTTP/1.1\r\nHost: podman\r\nConnection: close\r\n\r\n")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 64)
	_, _ = c.Read(buf)
	_ = c.Close()
	if len(checked.seen()) != 1 || len(other.seen()) != 0 {
		t.Fatalf("checked %v, other %v", checked.seen(), other.seen())
	}
	// And a fresh open now refuses the symlink.
	if _, _, err := w.openSocket(); !errors.Is(err, ErrContainerSocket) {
		t.Fatalf("opened through a symlink: %v", err)
	}
}

// TestOpenSocketRefusesLinks: a symlinked user folder, podman folder or
// socket is refused, and a list through the real socket works.
func TestOpenSocketRefusesLinks(t *testing.T) {
	target := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("[]")) })
	real := filepath.Join(target.dir, strconv.Itoa(os.Getuid()), "podman")
	for name, link := range map[string]func(dir, user string) error{
		"user folder": func(dir, user string) error {
			return os.Symlink(filepath.Dir(real), user)
		},
		"podman folder": func(_, user string) error {
			if err := os.Mkdir(user, 0o700); err != nil {
				return err
			}
			return os.Symlink(real, filepath.Join(user, "podman"))
		},
		"socket": func(_, user string) error {
			if err := os.MkdirAll(filepath.Join(user, "podman"), 0o700); err != nil {
				return err
			}
			return os.Symlink(filepath.Join(real, "podman.sock"), filepath.Join(user, "podman", "podman.sock"))
		},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			if err := link(dir, filepath.Join(dir, strconv.Itoa(os.Getuid()))); err != nil {
				t.Fatal(err)
			}
			w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: dir})
			defer w.Close()
			if _, err := w.List(context.Background()); !errors.Is(err, ErrContainerSocket) {
				t.Fatalf("followed a symlinked %s: %v", name, err)
			}
		})
	}
	if seen := strings.Join(target.seen(), ","); seen != "" {
		t.Fatalf("a request reached the target: %s", seen)
	}
	w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: target.dir})
	defer w.Close()
	if _, err := w.List(context.Background()); err != nil {
		t.Fatalf("the real socket: %v", err)
	}
}
