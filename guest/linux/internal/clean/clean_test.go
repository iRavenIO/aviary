package clean

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type fakeRunner struct{ calls [][]string }

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	f.calls = append(f.calls, append([]string{name}, args...))
	return nil, nil
}

func put(t *testing.T, root, p, content string) {
	t.Helper()
	full := filepath.Join(root, p)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func exists(root, p string) bool {
	_, err := os.Lstat(filepath.Join(root, p))
	return err == nil
}

func populated(t *testing.T) string {
	root := t.TempDir()
	put(t, root, BuildCAPath, "ca")
	put(t, root, "/root/.bash_history", "ls")
	put(t, root, "/home/dev/.zsh_history", "ls")
	put(t, root, "/home/dev/.bashrc", "keep")
	put(t, root, "/tmp/a/b", "x")
	put(t, root, "/var/tmp/c", "x")
	put(t, root, "/var/cache/apt/archives/x.deb", "x")
	put(t, root, "/var/lib/apt/lists/x", "x")
	put(t, root, "/root/.cache/pip/y", "x")
	put(t, root, "/var/log/syslog", "x")
	put(t, root, "/var/log/journal/z/system.journal", "x")
	put(t, root, "/var/lib/aviary/state.json", "x")
	put(t, root, "/etc/machine-id", "0123456789abcdef\n")
	put(t, root, "/etc/aviary/image.json", "{}")
	put(t, root, "/usr/bin/tool", "keep")
	return root
}

func TestCleanRemovesEverythingOnTheList(t *testing.T) {
	root := populated(t)
	r := &fakeRunner{}
	c := &Cleaner{Root: root, Runner: r}
	if _, err := c.Clean(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	for _, gone := range []string{
		BuildCAPath, "/root/.bash_history", "/home/dev/.zsh_history", "/tmp/a", "/var/tmp/c",
		"/var/cache/apt/archives", "/var/lib/apt/lists/x", "/root/.cache/pip", "/var/log/syslog",
		"/var/log/journal", "/var/lib/aviary",
	} {
		if exists(root, gone) {
			t.Errorf("%s still exists", gone)
		}
	}
	for _, kept := range []string{"/home/dev/.bashrc", "/usr/bin/tool", "/etc/aviary/image.json", "/tmp", "/var/tmp", "/var/log"} {
		if !exists(root, kept) {
			t.Errorf("%s was removed", kept)
		}
	}
	id, err := os.ReadFile(filepath.Join(root, "etc/machine-id"))
	if err != nil || len(id) != 0 {
		t.Fatalf("machine-id: %q, %v", id, err)
	}
	if len(r.calls) != 1 || r.calls[0][0] != "update-ca-certificates" {
		t.Fatalf("calls %v", r.calls)
	}
}

func TestCleanRemovesRunStateAndKeepsTheSystemGitConfig(t *testing.T) {
	root := populated(t)
	put(t, root, "/home/agent/.claude.json", "{}")
	put(t, root, "/root/.claude.json", "{}")
	put(t, root, "/etc/gitconfig", "[url]")
	c := &Cleaner{Root: root, Runner: &fakeRunner{}}
	if _, err := c.Clean(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	for _, gone := range []string{"/home/agent/.claude.json", "/root/.claude.json", BuildCAPath} {
		if exists(root, gone) {
			t.Errorf("%s still exists", gone)
		}
	}
	if !exists(root, "/etc/gitconfig") {
		t.Error("the system git configuration was removed")
	}
}

func TestCleanWithoutCADoesNotRefreshStore(t *testing.T) {
	root := t.TempDir()
	r := &fakeRunner{}
	if _, err := (&Cleaner{Root: root, Runner: r}).Clean(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if len(r.calls) != 0 {
		t.Fatalf("calls %v", r.calls)
	}
	// machine-id is created empty when it was missing.
	if !exists(root, "etc/machine-id") {
		t.Fatal("machine-id missing")
	}
}

func TestCleanFailsWhenProjectPathExists(t *testing.T) {
	root := populated(t)
	put(t, root, "/Users/kousha/proj/file", "x")
	_, err := (&Cleaner{Root: root}).Clean(context.Background(), "/Users/kousha/proj")
	if err == nil || !strings.Contains(err.Error(), "/Users/kousha/proj") {
		t.Fatalf("err %v", err)
	}
	// The cleanup still ran.
	if exists(root, "/var/lib/aviary") {
		t.Fatal("cleanup stopped at the failure")
	}
}

func TestCleanFailsWhenProjectPathIsAFile(t *testing.T) {
	root := t.TempDir()
	put(t, root, "/work/proj", "x")
	if _, err := (&Cleaner{Root: root}).Clean(context.Background(), "/work/proj"); err == nil {
		t.Fatal("want an error")
	}
}

func TestCleanPassesWhenProjectPathAbsent(t *testing.T) {
	root := populated(t)
	if _, err := (&Cleaner{Root: root}).Clean(context.Background(), "/Users/kousha/proj"); err != nil {
		t.Fatal(err)
	}
}

func TestCleanRefusesBadProjectPath(t *testing.T) {
	for _, p := range []string{"relative/path", "/", "/."} {
		if _, err := (&Cleaner{Root: t.TempDir()}).Clean(context.Background(), p); err == nil {
			t.Errorf("%q accepted", p)
		}
	}
}

func TestCleanDoesNotFollowLinkedFolder(t *testing.T) {
	root := t.TempDir()
	outside := t.TempDir()
	put(t, outside, "keep", "x")
	if err := os.MkdirAll(filepath.Join(root, "var"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "tmp")); err != nil {
		t.Fatal(err)
	}
	if _, err := (&Cleaner{Root: root}).Clean(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if !exists(outside, "keep") {
		t.Fatal("the removal followed a link out of the root")
	}
}
