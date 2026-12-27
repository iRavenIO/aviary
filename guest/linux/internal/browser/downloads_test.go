package browser

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// realTemp is a temporary folder without links in its path (on macOS
// /var is a link), since the move refuses any link on the way.
func realTemp(t *testing.T) string {
	d, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func downloadDirs(t *testing.T) (src, dst string) {
	src, dst = realTemp(t), realTemp(t)
	if err := os.WriteFile(filepath.Join(src, "guid-1"), []byte("pdf"), 0o600); err != nil {
		t.Fatal(err)
	}
	return src, dst
}

func TestMoveDownloadFile(t *testing.T) {
	src, dst := downloadDirs(t)
	if err := moveDownloadFile(src, "guid-1", dst, "report.pdf", -1, -1); err != nil {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(filepath.Join(dst, "report.pdf")); err != nil || string(got) != "pdf" {
		t.Fatalf("moved %q %v", got, err)
	}
	if _, err := os.Lstat(filepath.Join(src, "guid-1")); !os.IsNotExist(err) {
		t.Fatal("the source stayed")
	}
}

// Negative: names with '/', "..", a leading dot or NUL are refused, and
// nothing leaves the download folder.
func TestMoveDownloadRefusesNames(t *testing.T) {
	src, dst := downloadDirs(t)
	for _, name := range []string{"../x", "a/b", "..", ".bashrc", "", "/etc/x", "a\x00b"} {
		if err := moveDownloadFile(src, "guid-1", dst, name, -1, -1); err == nil {
			t.Fatalf("name %q accepted", name)
		}
	}
	if err := moveDownloadFile(src, "../guid-1", dst, "x", -1, -1); err == nil {
		t.Fatal("a source name with .. accepted")
	}
	if _, err := os.Stat(filepath.Join(src, "guid-1")); err != nil {
		t.Fatal("the download moved")
	}
	if entries, _ := os.ReadDir(dst); len(entries) != 0 {
		t.Fatalf("project folder got %v", entries)
	}
}

// Negative: links the agent planted are never followed: a source that is a
// symlink or a hard link, and a symlink at the target name.
func TestMoveDownloadRefusesLinks(t *testing.T) {
	src, dst := downloadDirs(t)
	secret := filepath.Join(t.TempDir(), "secret")
	if err := os.WriteFile(secret, []byte("root only"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secret, filepath.Join(src, "guid-2")); err != nil {
		t.Fatal(err)
	}
	if err := moveDownloadFile(src, "guid-2", dst, "a", -1, -1); err == nil {
		t.Fatal("a symlink source accepted")
	}
	if err := os.Link(secret, filepath.Join(src, "guid-3")); err != nil {
		t.Fatal(err)
	}
	if err := moveDownloadFile(src, "guid-3", dst, "b", -1, -1); err == nil {
		t.Fatal("a hard-linked source accepted")
	}
	target := filepath.Join(t.TempDir(), "victim")
	if err := os.Symlink(target, filepath.Join(dst, "c")); err != nil {
		t.Fatal(err)
	}
	if err := moveDownloadFile(src, "guid-1", dst, "c", -1, -1); err == nil {
		t.Fatal("a symlink at the target accepted")
	}
	if _, err := os.Lstat(target); !os.IsNotExist(err) {
		t.Fatal("wrote through the planted link")
	}
	if _, err := os.Stat(filepath.Join(src, "guid-1")); err != nil {
		t.Fatal("the download was lost")
	}
	// A download folder that is itself a link is refused.
	linked := filepath.Join(t.TempDir(), "Downloads")
	if err := os.Symlink(src, linked); err != nil {
		t.Fatal(err)
	}
	if err := moveDownloadFile(linked, "guid-1", dst, "d", -1, -1); err == nil {
		t.Fatal("a linked download folder accepted")
	}
	// a project folder that is a link, or has one on its way, is
	// refused, and nothing is made where it leads.
	elsewhere := realTemp(t)
	swapped := filepath.Join(realTemp(t), "project")
	if err := os.Symlink(elsewhere, swapped); err != nil {
		t.Fatal(err)
	}
	for _, d := range []string{swapped, filepath.Join(swapped, ".")} {
		if err := moveDownloadFile(src, "guid-1", d, "e", -1, -1); err == nil {
			t.Fatalf("project folder %s through a link accepted", d)
		}
	}
	if err := os.Mkdir(filepath.Join(elsewhere, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := moveDownloadFile(src, "guid-1", filepath.Join(swapped, "sub"), "f", -1, -1); err == nil {
		t.Fatal("a link on the way to the project folder accepted")
	}
	if entries, _ := os.ReadDir(elsewhere); len(entries) != 1 {
		t.Fatalf("made through the link: %v", entries)
	}
}

// The host's moveDownload moves a completed download into the project folder
// from the run and takes it off the list; before configureRun it is refused.
func TestHostMoveDownload(t *testing.T) {
	f := newFakeChrome(t)
	src, dst := downloadDirs(t)
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}, DownloadDir: src})
	t.Cleanup(b.Stop)
	configured := false
	b.SetRun(RunHooks{Project: func() (string, int, int, bool) { return dst, -1, -1, configured }})
	h := connectHost(t, b)
	h.send(proto.BrowserLock{Epoch: 1})
	if err := b.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.event("Browser.downloadWillBegin", map[string]any{"guid": "guid-1", "suggestedFilename": "../../r.pdf"}, "")
	f.event("Browser.downloadProgress", map[string]any{"guid": "guid-1", "state": "completed", "totalBytes": 3, "receivedBytes": 3}, "")
	b.sync(t)
	if err := b.moveDownload("guid-1"); err == nil {
		t.Fatal("moved before configureRun")
	}
	configured = true
	if err := b.moveDownload("nope"); err == nil {
		t.Fatal("an unknown id accepted")
	}
	if err := b.moveDownload("guid-1"); err != nil {
		t.Fatal(err)
	}
	entries, _ := os.ReadDir(dst)
	if len(entries) != 1 || entries[0].Name() == "" || entries[0].Name()[0] == '.' {
		t.Fatalf("project folder %v", entries)
	}
	b.mu.Lock()
	n := len(b.downloads)
	b.mu.Unlock()
	if n != 0 {
		t.Fatal("the moved download stayed on the list")
	}
}
