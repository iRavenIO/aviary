package run

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// writeSystem writes into a temporary folder that stands for /etc, owned by
// the user the test runs as.
func writeSystem(etc string, files ...proto.SystemFile) error {
	return writeSystemFiles(etc, os.Getuid(), os.Getgid(), files)
}

func sf(path, mode, data string) proto.SystemFile {
	return proto.SystemFile{Path: path, Mode: mode, Data: []byte(data)}
}

func newEtc(t *testing.T) string {
	t.Helper()
	etc := t.TempDir()
	if err := os.Chmod(etc, 0o755); err != nil {
		t.Fatal(err)
	}
	return etc
}

func assertFile(t *testing.T, p string, mode os.FileMode, data string) {
	t.Helper()
	info, err := os.Lstat(p)
	if err != nil {
		t.Fatal(err)
	}
	if !info.Mode().IsRegular() || info.Mode().Perm() != mode {
		t.Errorf("%s: mode %v, want a plain file %v", p, info.Mode(), mode)
	}
	got, err := os.ReadFile(p)
	if err != nil || string(got) != data {
		t.Errorf("%s: %q, %v; want %q", p, got, err, data)
	}
}

func TestSystemFilesAreWrittenWithModeContentAndFolders(t *testing.T) {
	etc := newEtc(t)
	err := writeSystem(etc,
		sf("/etc/claude-code/managed-settings.d/50-aviary-run.json", "0644", `{"a":1}`),
		sf("/etc/aviary-secret", "0600", "s"))
	if err != nil {
		t.Fatal(err)
	}
	assertFile(t, filepath.Join(etc, "claude-code/managed-settings.d/50-aviary-run.json"), 0o644, `{"a":1}`)
	assertFile(t, filepath.Join(etc, "aviary-secret"), 0o600, "s")
	for _, d := range []string{"claude-code", "claude-code/managed-settings.d"} {
		info, err := os.Stat(filepath.Join(etc, d))
		if err != nil || info.Mode().Perm() != 0o755 {
			t.Errorf("%s: %v, %v; want a folder 0755", d, info, err)
		}
	}
	// No temporary file stays.
	entries, _ := os.ReadDir(filepath.Join(etc, "claude-code/managed-settings.d"))
	if len(entries) != 1 {
		t.Errorf("folder holds %d entries, want 1", len(entries))
	}
}

func TestSystemFileReplacesAnOldFile(t *testing.T) {
	etc := newEtc(t)
	p := filepath.Join(etc, "x.json")
	if err := os.WriteFile(p, []byte("old content that is longer"), 0o600); err != nil {
		t.Fatal(err)
	}
	// A hard link to the old file keeps the old content: the write is not
	// through the old inode.
	other := filepath.Join(t.TempDir(), "other")
	linked := os.Link(p, other) == nil
	if err := writeSystem(etc, sf("/etc/x.json", "0644", "{}")); err != nil {
		t.Fatal(err)
	}
	assertFile(t, p, 0o644, "{}")
	if linked {
		if got, _ := os.ReadFile(other); string(got) != "old content that is longer" {
			t.Errorf("the hard link was written through: %q", got)
		}
	}
}

// Security: a link at the target is replaced by the file, the link's target
// is not written.
func TestSystemFileReplacesALinkAtTheTarget(t *testing.T) {
	etc := newEtc(t)
	victim := filepath.Join(t.TempDir(), "victim")
	if err := os.WriteFile(victim, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, filepath.Join(etc, "x.json")); err != nil {
		t.Fatal(err)
	}
	if err := writeSystem(etc, sf("/etc/x.json", "0644", "{}")); err != nil {
		t.Fatal(err)
	}
	assertFile(t, filepath.Join(etc, "x.json"), 0o644, "{}")
	if got, _ := os.ReadFile(victim); string(got) != "keep" {
		t.Errorf("the link was followed: victim holds %q", got)
	}
}

// Security: a link at a middle step is refused and nothing is written where
// it points.
func TestSystemFileThroughALinkedFolderIsRefused(t *testing.T) {
	for _, depth := range []string{"a", "a/b"} {
		etc := newEtc(t)
		outside := t.TempDir()
		if err := os.Chmod(outside, 0o755); err != nil {
			t.Fatal(err)
		}
		link := filepath.Join(etc, depth)
		if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, link); err != nil {
			t.Fatal(err)
		}
		err := writeSystem(etc, sf("/etc/a/b/c/x.json", "0644", "secret-data"))
		if err == nil {
			t.Fatalf("%s: a link on the way was followed", depth)
		}
		if strings.Contains(err.Error(), "secret-data") || !strings.Contains(err.Error(), "/etc/a/b/c/x.json") {
			t.Errorf("%s: the error must name the path and not the data: %v", depth, err)
		}
		entries, _ := os.ReadDir(outside)
		if len(entries) != 0 {
			t.Errorf("%s: %d entries written through the link", depth, len(entries))
		}
	}
}

// Security: the root folder itself must not be a link.
func TestSystemRootThatIsALinkIsRefused(t *testing.T) {
	etc := newEtc(t)
	link := filepath.Join(t.TempDir(), "etc")
	if err := os.Symlink(etc, link); err != nil {
		t.Fatal(err)
	}
	if err := writeSystem(link, sf("/etc/x", "0644", "")); err == nil {
		t.Fatal("a linked root was followed")
	}
	if _, err := os.Lstat(filepath.Join(etc, "x")); err == nil {
		t.Error("written through the linked root")
	}
}

// Security: a folder that group or other may write to, or that another user
// owns, is refused, the root folder included.
func TestSystemFileInAWritableOrForeignFolderIsRefused(t *testing.T) {
	for _, mode := range []os.FileMode{0o775, 0o757, 0o777} {
		etc := newEtc(t)
		d := filepath.Join(etc, "d")
		if err := os.Mkdir(d, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(d, mode); err != nil {
			t.Fatal(err)
		}
		if err := writeSystem(etc, sf("/etc/d/x", "0644", "")); err == nil {
			t.Errorf("a folder of mode %#o was taken", mode)
		}
		if _, err := os.Lstat(filepath.Join(d, "x")); err == nil {
			t.Errorf("written into a folder of mode %#o", mode)
		}
		if err := os.Chmod(etc, mode); err != nil {
			t.Fatal(err)
		}
		if err := writeSystem(etc, sf("/etc/y", "0644", "")); err == nil {
			t.Errorf("a root folder of mode %#o was taken", mode)
		}
	}
	// Owned by another user: the test cannot chown, so it names another uid.
	etc := newEtc(t)
	if err := os.Mkdir(filepath.Join(etc, "d"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeSystemFiles(etc, os.Getuid()+1, os.Getgid(), []proto.SystemFile{sf("/etc/d/x", "0644", "")}); err == nil {
		t.Error("a folder of another owner was taken")
	}
}

func TestSystemFilePathsAreCheckedAgain(t *testing.T) {
	bad := []string{
		"", "etc/x", "/etc", "/etc/", "/etcx/y", "/tmp/x", "/etc/../x", "/etc/a/../b",
		"/etc/./x", "/etc//x", "/etc/x/", "/etc/x\x00y", "/etc/" + strings.Repeat("a", proto.SystemFilePathBytes),
	}
	for _, p := range bad {
		etc := newEtc(t)
		if err := writeSystem(etc, sf(p, "0644", "")); err == nil {
			t.Errorf("path %q was taken", p)
		}
		if entries, _ := os.ReadDir(etc); len(entries) != 0 {
			t.Errorf("path %q wrote %d entries", p, len(entries))
		}
	}
	etc := newEtc(t)
	for _, mode := range []string{"0755", "0666", "644", "4644", ""} {
		if err := writeSystem(etc, sf("/etc/x", mode, "")); err == nil {
			t.Errorf("mode %q was taken", mode)
		}
	}
	// One refused path leaves the others unwritten.
	if err := writeSystem(etc, sf("/etc/good", "0644", ""), sf("/etc/../bad", "0644", "")); err == nil {
		t.Error("a list with a bad path was taken")
	}
	if err := writeSystem(etc, sf("/etc/x", "0644", ""), sf("/etc/x", "0644", "")); err == nil {
		t.Error("a path named twice was taken")
	}
	if entries, _ := os.ReadDir(etc); len(entries) != 0 {
		t.Errorf("a refused list wrote %d entries", len(entries))
	}
}

func TestSystemFileLimitsAreChecked(t *testing.T) {
	etc := newEtc(t)
	var many []proto.SystemFile
	for i := 0; i <= proto.SystemFiles; i++ {
		many = append(many, sf("/etc/f"+string(rune('a'+i)), "0644", ""))
	}
	if err := writeSystem(etc, many...); err == nil {
		t.Error("too many files were taken")
	}
	big := proto.SystemFile{Path: "/etc/big", Mode: "0644", Data: bytes.Repeat([]byte{'x'}, proto.SystemFilesBytes+1)}
	if err := writeSystem(etc, big); err == nil {
		t.Error("too many bytes were taken")
	}
	big.Data = big.Data[:proto.SystemFilesBytes]
	if err := writeSystem(etc, big); err != nil {
		t.Errorf("the limit was refused: %v", err)
	}
}

// Something that is not a file at the target fails the write.
func TestSystemFileOverAFolderIsRefused(t *testing.T) {
	etc := newEtc(t)
	if err := os.MkdirAll(filepath.Join(etc, "x", "inner"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeSystem(etc, sf("/etc/x", "0644", "")); err == nil {
		t.Error("a folder at the target was replaced")
	}
	entries, _ := os.ReadDir(etc)
	if len(entries) != 1 {
		t.Errorf("a temporary file stayed: %d entries", len(entries))
	}
}

func TestNoSystemFilesTouchNothing(t *testing.T) {
	if err := WriteSystemFiles("/nonexistent-aviary-root", nil); err != nil {
		t.Errorf("no files: %v", err)
	}
}

// Configure writes the system files below systemRoot and fails when it
// cannot: here the root is not owned by root (the test does not run as
// root), so the folder check refuses it and nothing is written. The error
// names the path and not the data.
func TestConfigureFailsWhenASystemFileCannotBeWritten(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("runs as root: the folder check would pass")
	}
	etc := newEtc(t)
	old := systemRoot
	systemRoot = etc
	t.Cleanup(func() { systemRoot = old })
	e := newEnv(t, nil)
	m := testConfigure(e.home)
	m.MountPath, m.WorkingFolder = e.root, e.root
	m.SystemFiles = []proto.SystemFile{sf("/etc/claude-code/managed-settings.d/50-aviary-run.json", "0644", "secret-data")}
	err := e.r.Configure(m)
	if err == nil || !strings.Contains(err.Error(), "50-aviary-run.json") || strings.Contains(err.Error(), "secret-data") {
		t.Fatalf("configure: %v", err)
	}
	if entries, _ := os.ReadDir(etc); len(entries) != 0 {
		t.Errorf("%d entries written", len(entries))
	}
}

// Security: a file, a hard link or a link that someone put at the temporary
// name is not opened or written through; the write fails and the file it
// points at keeps its content.
func TestSystemFileTemporaryNameIsNotFollowed(t *testing.T) {
	saved := systemTempName
	t.Cleanup(func() { systemTempName = saved })
	systemTempName = func() (string, error) { return ".aviary-fixed.tmp", nil }
	for name, plant := range map[string]func(target, at string) error{
		"hard link": os.Link,
		"link":      os.Symlink,
	} {
		t.Run(name, func(t *testing.T) {
			etc := newEtc(t)
			target := filepath.Join(t.TempDir(), "victim")
			if err := os.WriteFile(target, []byte("keep"), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := plant(target, filepath.Join(etc, ".aviary-fixed.tmp")); err != nil {
				t.Fatal(err)
			}
			if err := writeSystem(etc, sf("/etc/aviary-x.json", "0644", "new")); err == nil {
				t.Error("the write went through a planted temporary name")
			}
			if got, err := os.ReadFile(target); err != nil || string(got) != "keep" {
				t.Errorf("victim: %q, %v", got, err)
			}
			if _, err := os.Lstat(filepath.Join(etc, "aviary-x.json")); err == nil {
				t.Error("the file was written")
			}
		})
	}
}

// The temporary name is random: two names differ.
func TestSystemFileTemporaryNameIsRandom(t *testing.T) {
	a, errA := systemTempName()
	b, errB := systemTempName()
	if errA != nil || errB != nil || a == b || !strings.HasPrefix(a, ".aviary-") || len(a) != len(".aviary-")+16+len(".tmp") {
		t.Errorf("%q %v, %q %v", a, errA, b, errB)
	}
}

// Guest protocol 16 (lean context): 16 files and 32 KiB in all are
// written; 17 files or one byte more are refused and nothing is written. The
// numbers are written out so a change of a limit fails here.
func TestProtocol13SystemFileLimitsAreWritten(t *testing.T) {
	etc := newEtc(t)
	var files []proto.SystemFile
	for i := range 16 {
		files = append(files, proto.SystemFile{
			Path: "/etc/claude-code/.claude/agents/a" + string(rune('a'+i)) + ".md",
			Mode: "0644", Data: bytes.Repeat([]byte{'x'}, 2048),
		})
	}
	if err := writeSystem(etc, files...); err != nil {
		t.Fatalf("16 files of 32 KiB: %v", err)
	}
	entries, _ := os.ReadDir(filepath.Join(etc, "claude-code/.claude/agents"))
	if len(entries) != 16 {
		t.Errorf("%d files written, want 16", len(entries))
	}

	// Security: a 17th file is refused before anything is written.
	etc = newEtc(t)
	more := append(append([]proto.SystemFile{}, files...), sf("/etc/claude-code/.claude/agents/q.md", "0644", ""))
	if err := writeSystem(etc, more...); err == nil {
		t.Error("17 files were taken")
	}
	// Security: one byte above 32 KiB is refused before anything is written.
	over := append([]proto.SystemFile{}, files...)
	over[15].Data = bytes.Repeat([]byte{'x'}, 2049)
	if err := writeSystem(etc, over...); err == nil {
		t.Error("32 KiB and one byte were taken")
	}
	if entries, _ := os.ReadDir(etc); len(entries) != 0 {
		t.Errorf("a refused list wrote %d entries", len(entries))
	}
}

// A subagent definition in a new nested folder: each new folder is owned by
// the given owner (root in the guest) with mode 0755, the file 0644.
func TestSystemFileInANewNestedFolderIsOwnedAndPlain(t *testing.T) {
	etc := newEtc(t)
	old := syscall.Umask(0o077) // a strict umask must not change the modes
	defer syscall.Umask(old)
	if err := writeSystem(etc, sf("/etc/claude-code/.claude/agents/x.md", "0644", "---\nname: x\n---\n")); err != nil {
		t.Fatal(err)
	}
	assertFile(t, filepath.Join(etc, "claude-code/.claude/agents/x.md"), 0o644, "---\nname: x\n---\n")
	for _, d := range []string{"claude-code", "claude-code/.claude", "claude-code/.claude/agents", "claude-code/.claude/agents/x.md"} {
		info, err := os.Lstat(filepath.Join(etc, d))
		if err != nil {
			t.Fatal(err)
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok || int(st.Uid) != os.Getuid() || int(st.Gid) != os.Getgid() {
			t.Errorf("%s: owner %v, want %d:%d", d, info.Sys(), os.Getuid(), os.Getgid())
		}
		if strings.HasSuffix(d, ".md") {
			continue
		}
		if !info.IsDir() || info.Mode().Perm() != 0o755 {
			t.Errorf("%s: %v, want a folder 0755", d, info.Mode())
		}
	}
}

// Security: a link at any folder step of the agents path is refused and
// nothing is written where it points.
func TestSystemFileThroughALinkedAgentsFolderIsRefused(t *testing.T) {
	for _, step := range []string{"claude-code", "claude-code/.claude", "claude-code/.claude/agents"} {
		etc := newEtc(t)
		outside := t.TempDir()
		if err := os.Chmod(outside, 0o755); err != nil {
			t.Fatal(err)
		}
		link := filepath.Join(etc, step)
		if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, link); err != nil {
			t.Fatal(err)
		}
		err := writeSystem(etc, sf("/etc/claude-code/.claude/agents/x.md", "0644", "secret-data"))
		if err == nil {
			t.Fatalf("%s: a link on the way was followed", step)
		}
		if strings.Contains(err.Error(), "secret-data") {
			t.Errorf("%s: the error names the data: %v", step, err)
		}
		if entries, _ := os.ReadDir(outside); len(entries) != 0 {
			t.Errorf("%s: %d entries written through the link", step, len(entries))
		}
	}
}

// A disk that boots again keeps no system file that the new run does not send,
// and the list from the disk cannot name anything outside etc.
func TestAnEarlierRunsSystemFilesAreRemoved(t *testing.T) {
	etc := newEtc(t)
	uid, gid := os.Getuid(), os.Getgid()
	first := []proto.SystemFile{sf("/etc/a/old.json", "0644", "1"), sf("/etc/a/kept.json", "0644", "2")}
	if err := replaceSystemFiles(etc, uid, gid, first); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "victim")
	if err := os.WriteFile(outside, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Dir(outside), filepath.Join(etc, "link")); err != nil {
		t.Fatal(err)
	}
	list := filepath.Join(etc, "aviary", ".system-files")
	forged := "/etc/a/old.json\n/etc/a/kept.json\n/etc/link/victim\n/etc/../" + outside + "\n" + outside + "\n"
	if err := os.WriteFile(list, []byte(forged), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := replaceSystemFiles(etc, uid, gid, first[1:]); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(filepath.Join(etc, "a", "old.json")); !os.IsNotExist(err) {
		t.Fatalf("the old file is still there: %v", err)
	}
	assertFile(t, filepath.Join(etc, "a", "kept.json"), 0o644, "2")
	assertFile(t, outside, 0o600, "x")
}
