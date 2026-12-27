package run

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"golang.org/x/sys/unix"
)

func writeHome(home string, files ...proto.HomeFile) error {
	return WriteHomeFiles(home, os.Getuid(), os.Getgid(), files, seedRules())
}

func hf(path, data string) proto.HomeFile {
	return proto.HomeFile{Path: path, Mode: "0640", Data: []byte(data)}
}

func TestHomeFilesAreWrittenWithTheirMode(t *testing.T) {
	home := t.TempDir()
	if err := writeHome(home, hf(".claude.json", "{}"), hf(".claude/settings/user.json", "x")); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{".claude.json": "{}", ".claude/settings/user.json": "x"} {
		full := filepath.Join(home, path)
		got, err := os.ReadFile(full)
		if err != nil || string(got) != want {
			t.Fatalf("%s: %q, %v", path, got, err)
		}
		st, _ := os.Stat(full)
		want := os.FileMode(0o640)
		if path == ".claude.json" {
			want = 0o600 // a new ~/.claude.json is owner-only
		}
		if st.Mode().Perm() != want {
			t.Fatalf("%s: mode %v", path, st.Mode().Perm())
		}
	}
	st, _ := os.Stat(filepath.Join(home, ".claude"))
	if st.Mode().Perm() != 0o700 {
		t.Fatalf("folder mode %v", st.Mode().Perm())
	}
}

func TestHomeFilePathsThatEscapeAreRefused(t *testing.T) {
	for _, p := range []string{
		"", "/etc/passwd", "../x", "a/../../x", "a/..", "./a", "a/./b", "a//b", "a/", "..", ".",
		"a\x00b",
	} {
		parent := t.TempDir()
		home := filepath.Join(parent, "home")
		if err := os.Mkdir(home, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := writeHome(home, hf(p, "pwned")); err == nil {
			t.Errorf("path %q: no error", p)
		}
		// Nothing was written beside or above the home, or in it.
		if left := listAll(t, parent); len(left) != 1 || left[0] != "home" {
			t.Errorf("path %q: %v", p, left)
		}
	}
}

func listAll(t *testing.T, dir string) []string {
	t.Helper()
	var out []string
	err := filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(dir, p)
		if rel != "." {
			out = append(out, rel)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// A bad path later in the list leaves the home as it was: all paths are
// checked before the first write.
func TestHomeFilesCheckEveryPathBeforeTheFirstWrite(t *testing.T) {
	home := t.TempDir()
	if err := writeHome(home, hf("good", "x"), hf("../bad", "y")); err == nil {
		t.Fatal("no error")
	}
	if left := listAll(t, home); len(left) != 0 {
		t.Fatalf("left %v", left)
	}
}

func TestHomeFileThroughALinkedFolderIsRefused(t *testing.T) {
	outside := t.TempDir()
	home := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(home, ".claude")); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, hf(".claude/settings.json", "pwned")); err == nil {
		t.Fatal("no error")
	}
	if left := listAll(t, outside); len(left) != 0 {
		t.Fatalf("written outside the home: %v", left)
	}
}

func TestHomeFileThroughADeepLinkedFolderIsRefused(t *testing.T) {
	outside := t.TempDir()
	home := t.TempDir()
	if err := os.Mkdir(filepath.Join(home, "a"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(home, "a", "b")); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, hf("a/b/c/d", "pwned")); err == nil {
		t.Fatal("no error")
	}
	if left := listAll(t, outside); len(left) != 0 {
		t.Fatalf("written outside the home: %v", left)
	}
}

func TestHomeFileOverALinkIsRefused(t *testing.T) {
	outside := filepath.Join(t.TempDir(), "target")
	if err := os.WriteFile(outside, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	home := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(home, "f")); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, hf("f", "pwned")); err == nil {
		t.Fatal("no error")
	}
	if got, _ := os.ReadFile(outside); string(got) != "keep" {
		t.Fatalf("the link's target changed: %q", got)
	}
}

func TestHomeThatIsALinkIsRefused(t *testing.T) {
	outside := t.TempDir()
	base := t.TempDir()
	home := filepath.Join(base, "home")
	if err := os.Symlink(outside, home); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, hf("f", "pwned")); err == nil {
		t.Fatal("no error")
	}
	if left := listAll(t, outside); len(left) != 0 {
		t.Fatalf("written outside: %v", left)
	}
}

// A hard link to a file outside is replaced, not written through.
func TestHomeFileReplacesAHardLinkWithoutWritingThroughIt(t *testing.T) {
	outside := filepath.Join(t.TempDir(), "target")
	if err := os.WriteFile(outside, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	home := t.TempDir()
	if err := os.Link(outside, filepath.Join(home, "f")); err != nil {
		t.Skipf("no hard links here: %v", err)
	}
	if err := writeHome(home, hf("f", "new")); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(outside); string(got) != "keep" {
		t.Fatalf("the other name changed: %q", got)
	}
	if got, _ := os.ReadFile(filepath.Join(home, "f")); string(got) != "new" {
		t.Fatalf("home file %q", got)
	}
}

func TestHomeFileOverAFolderOrUnderAFileIsRefused(t *testing.T) {
	home := t.TempDir()
	if err := os.Mkdir(filepath.Join(home, "d"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, "file"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, hf("d", "x")); err == nil {
		t.Error("a folder was replaced")
	}
	if err := writeHome(home, hf("file/x", "x")); err == nil {
		t.Error("a file served as a folder")
	}
}

func TestHomeFileLimitsAreChecked(t *testing.T) {
	home := t.TempDir()
	many := make([]proto.HomeFile, proto.HomeFiles+1)
	for i := range many {
		many[i] = hf(strings.Repeat("a", i+1), "")
	}
	if err := writeHome(home, many...); err == nil {
		t.Error("too many files")
	}
	big := hf("big", strings.Repeat("x", proto.HomeFilesBytes+1))
	if err := writeHome(home, big); err == nil {
		t.Error("too many bytes")
	}
	bad := hf("m", "x")
	bad.Mode = "4755"
	if err := writeHome(home, bad); err == nil {
		t.Error("a setuid mode")
	}
}

func mergeFile(path, data, mode string) proto.HomeFile {
	return proto.HomeFile{Path: path, Mode: mode, Data: []byte(data)}
}

// The person's file stays when the replacement cannot be finished.
func TestFailedMergedWriteKeepsTheOldFileAndLeavesNoTemp(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root can chown to any user")
	}
	home := t.TempDir()
	full := filepath.Join(home, ".claude.json")
	if err := os.WriteFile(full, []byte(`{"mine":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	err := WriteHomeFiles(home, os.Getuid()+1, os.Getgid(),
		[]proto.HomeFile{mergeFile(".claude.json", `{"x":2}`, "0600")}, seedRules())
	if err == nil {
		t.Fatal("no error")
	}
	got, _ := os.ReadFile(full)
	if string(got) != `{"mine":1}` {
		t.Fatalf("file changed: %q", got)
	}
	entries, _ := os.ReadDir(home)
	if len(entries) != 1 {
		t.Fatalf("temp file left: %v", entries)
	}
}

// A file over the limit is left as it is, never written back cut.
func TestLargeMergedFilesAreLeftUnchanged(t *testing.T) {
	home := t.TempDir()
	md := strings.Repeat("a", (1<<20)+1)
	js := `{"pad":"` + strings.Repeat("a", (16<<20)) + `"}`
	if err := os.MkdirAll(filepath.Join(home, ".claude"), 0o700); err != nil {
		t.Fatal(err)
	}
	for path, data := range map[string]string{".claude/CLAUDE.md": md, ".claude.json": js} {
		if err := os.WriteFile(filepath.Join(home, path), []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	err := writeHome(home,
		mergeFile(".claude/CLAUDE.md", blockStart+"\nx\n"+blockEnd+"\n", "0644"),
		mergeFile(".claude.json", `{"mcpServers":{}}`, "0600"))
	if err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{".claude/CLAUDE.md": md, ".claude.json": js} {
		got, _ := os.ReadFile(filepath.Join(home, path))
		if string(got) != want {
			t.Fatalf("%s changed (%d bytes)", path, len(got))
		}
	}
}

// A merge keeps the existing mode; a new ~/.claude.json is owner-only.
func TestMergedFileModes(t *testing.T) {
	home := t.TempDir()
	full := filepath.Join(home, ".claude.json")
	if err := os.WriteFile(full, []byte(`{}`), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(full, 0o640); err != nil {
		t.Fatal(err)
	}
	if err := writeHome(home, mergeFile(".claude.json", `{"a":1}`, "0644")); err != nil {
		t.Fatal(err)
	}
	if st, _ := os.Stat(full); st.Mode().Perm() != 0o640 {
		t.Fatalf("existing mode changed: %v", st.Mode().Perm())
	}
	fresh := t.TempDir()
	if err := writeHome(fresh, mergeFile(".claude.json", `{"a":1}`, "0644")); err != nil {
		t.Fatal(err)
	}
	if st, _ := os.Stat(filepath.Join(fresh, ".claude.json")); st.Mode().Perm() != 0o600 {
		t.Fatalf("new mode %v", st.Mode().Perm())
	}
}

// A named pipe at the merged path does not block the start and is left alone.
func TestPipeAtMergedPathDoesNotBlock(t *testing.T) {
	home := t.TempDir()
	if err := unix.Mkfifo(filepath.Join(home, ".claude.json"), 0o600); err != nil {
		t.Skip(err)
	}
	done := make(chan error, 1)
	go func() { done <- writeHome(home, mergeFile(".claude.json", `{"a":1}`, "0600")) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("blocked on a pipe")
	}
	st, _ := os.Lstat(filepath.Join(home, ".claude.json"))
	if st.Mode()&os.ModeNamedPipe == 0 {
		t.Fatal("pipe replaced")
	}
}
