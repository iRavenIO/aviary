package browser

import (
	"archive/tar"
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

func TestProfileRoundTripWithoutCaches(t *testing.T) {
	src := t.TempDir()
	for _, p := range []string{"Local State", "Default/Cookies", "Default/Cache/data_0", "Default/Code Cache/js/x",
		"GPUCache/index", "Default/Service Worker/CacheStorage/a", "Default/Service Worker/Database/b",
		"Default/Local Storage/leveldb/000003.log", "Default/IndexedDB/https_a.test_0.indexeddb.leveldb/CURRENT",
		"Default/Session Storage/MANIFEST", "Default/Preferences", "Default/Extensions/abc/1/manifest.json",
		"Default/Local Storage/Cache/x"} {
		full := filepath.Join(src, p)
		if err := os.MkdirAll(filepath.Dir(full), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(p), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink("/etc/passwd", filepath.Join(src, "SingletonLock")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/etc", filepath.Join(src, "Default/link")); err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	if err := PackProfile(src, &buf); err != nil {
		t.Fatal(err)
	}
	dst := t.TempDir()
	if err := UnpackProfile(bytes.NewReader(buf.Bytes()), dst, -1, -1); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"Default/Cookies", "Default/Local Storage/leveldb/000003.log",
		"Default/IndexedDB/https_a.test_0.indexeddb.leveldb/CURRENT", "Default/Session Storage/MANIFEST"} {
		if got, err := os.ReadFile(filepath.Join(dst, p)); err != nil || string(got) != p {
			t.Fatalf("%s: %q %v", p, got, err)
		}
	}
	// Only the allow-listed parts go in.
	for _, p := range []string{"Default/Cache", "Default/Code Cache", "GPUCache", "Default/Service Worker",
		"SingletonLock", "Default/link", "Local State", "Default/Preferences", "Default/Extensions",
		"Default/Local Storage/Cache"} {
		if _, err := os.Lstat(filepath.Join(dst, p)); !os.IsNotExist(err) {
			t.Fatalf("%s was restored", p)
		}
	}
}

func tarOf(t *testing.T, hdrs ...*tar.Header) []byte {
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	for _, h := range hdrs {
		if err := tw.WriteHeader(h); err != nil {
			t.Fatal(err)
		}
		if h.Size > 0 {
			_, _ = tw.Write(bytes.Repeat([]byte("x"), int(h.Size)))
		}
	}
	_ = tw.Close()
	return buf.Bytes()
}

// Negative: a tar from the host cannot write outside the profile.
func TestUnpackProfileRefusesEscapes(t *testing.T) {
	outside := t.TempDir()
	for name, hdr := range map[string]*tar.Header{
		"dot dot":   {Typeflag: tar.TypeReg, Name: "../escape", Size: 1, Mode: 0o600},
		"nested":    {Typeflag: tar.TypeReg, Name: "Default/../../escape", Size: 1, Mode: 0o600},
		"absolute":  {Typeflag: tar.TypeReg, Name: filepath.Join(outside, "escape"), Size: 1, Mode: 0o600},
		"symlink":   {Typeflag: tar.TypeSymlink, Name: "Default", Linkname: outside},
		"hard link": {Typeflag: tar.TypeLink, Name: "x", Linkname: "/etc/passwd"},
		"device":    {Typeflag: tar.TypeChar, Name: "dev"},
	} {
		dst := t.TempDir()
		if err := UnpackProfile(bytes.NewReader(tarOf(t, hdr)), dst, -1, -1); err == nil {
			t.Fatalf("%s accepted", name)
		}
	}
	if _, err := os.Lstat(filepath.Join(filepath.Dir(outside), "escape")); !os.IsNotExist(err) {
		t.Fatal("a file escaped")
	}
	// A link planted in the folder before the restore is not followed.
	dst := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(dst, "Default")); err != nil {
		t.Fatal(err)
	}
	err := UnpackProfile(bytes.NewReader(tarOf(t, &tar.Header{Typeflag: tar.TypeReg, Name: "Default/Cookies", Size: 1, Mode: 0o600})), dst, -1, -1)
	if err == nil {
		t.Fatal("wrote through a planted link")
	}
	if _, err := os.Lstat(filepath.Join(outside, "Cookies")); !os.IsNotExist(err) {
		t.Fatal("a file escaped through the link")
	}
}

// Negative: an entry over the size cap is refused and nothing of it stays.
func TestUnpackProfileRefusesOversize(t *testing.T) {
	old := profileBytes
	profileBytes = 8
	t.Cleanup(func() { profileBytes = old })
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	_ = tw.WriteHeader(&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Cookies", Size: 9, Mode: 0o600})
	_, _ = tw.Write([]byte("123456789"))
	_ = tw.Close()
	dst := t.TempDir()
	err := UnpackProfile(bytes.NewReader(buf.Bytes()), dst, -1, -1)
	if err == nil || !strings.Contains(err.Error(), "too large") {
		t.Fatalf("oversize accepted: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(dst, "Default/Cookies")); !os.IsNotExist(err) {
		t.Fatal("the oversize entry was written")
	}
}

// fakeBulk is the host's bulk connection: it sends in and keeps what the
// guest writes.
type fakeBulk struct {
	mu    sync.Mutex
	in    []byte
	out   bytes.Buffer
	calls int
	drops int
}

type bulkRW struct {
	io.Reader
	io.Writer
}

func (k *fakeBulk) transfer(_ context.Context, work func(io.ReadWriter) error) error {
	k.mu.Lock()
	k.calls++
	in := k.in
	k.mu.Unlock()
	var out bytes.Buffer
	err := work(bulkRW{bytes.NewReader(in), &out})
	k.mu.Lock()
	k.out.Write(out.Bytes())
	k.mu.Unlock()
	return err
}

func (k *fakeBulk) drop() {
	k.mu.Lock()
	k.drops++
	k.mu.Unlock()
}

func (k *fakeBulk) counts() (calls, drops int) {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.calls, k.drops
}

// profileBrowser is a Browser that has not started, with its profile in a
// temporary folder.
func profileBrowser(t *testing.T) (*Browser, *fakeChrome, *fakeBulk, string) {
	f := newFakeChrome(t)
	dir := filepath.Join(t.TempDir(), "profile")
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}, ProfileDir: dir,
		ProfileOwner: func() (int, int, error) { return -1, -1, nil }})
	t.Cleanup(b.Stop)
	k := &fakeBulk{}
	b.SetRun(RunHooks{Transfer: k.transfer, Drop: k.drop})
	return b, f, k, dir
}

func TestProfileRestoreBeforeStartAndSave(t *testing.T) {
	b, f, k, dir := profileBrowser(t)
	k.in = tarOf(t, &tar.Header{Typeflag: tar.TypeDir, Name: "Default/", Mode: 0o700},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Cookies", Size: 1, Mode: 0o600})
	h := connectHost(t, b)
	h.send(proto.BrowserProfile{Action: "restore"})
	h.send(proto.BrowserLock{Epoch: 1}) // handled after the restore: a sync point
	b.mu.Lock()
	launched := b.gen
	b.mu.Unlock()
	if launched != 0 {
		t.Fatal("chromium started before the restore")
	}
	waitFile(t, filepath.Join(dir, "Default/Cookies"))
	if err := b.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dir, "Default/Cache"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "Default/Cache/x"), []byte("c"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := b.saveProfile(context.Background()); err != nil {
		t.Fatal(err)
	}
	f.mu.Lock()
	stopped := f.stopped
	f.mu.Unlock()
	if !stopped {
		t.Fatal("chromium ran while the profile was packed")
	}
	tr := tar.NewReader(bytes.NewReader(k.out.Bytes()))
	var names []string
	for {
		hd, err := tr.Next()
		if err != nil {
			break
		}
		names = append(names, hd.Name)
	}
	if strings.Join(names, ",") != "Default/,Default/Cookies" {
		t.Fatalf("packed %v", names)
	}
}

// Negative: a restore after Chromium started, or a second one, is refused
// and the waiting bulk connection is dropped; nothing is written.
func TestProfileRestoreRefusedAfterStart(t *testing.T) {
	b, _, k, dir := profileBrowser(t)
	k.in = tarOf(t, &tar.Header{Typeflag: tar.TypeReg, Name: "Cookies", Size: 1, Mode: 0o600})
	if err := b.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := b.restoreProfile(context.Background()); err == nil {
		t.Fatal("restore after start accepted")
	}
	if calls, drops := k.counts(); calls != 0 || drops != 1 {
		t.Fatalf("calls %d drops %d", calls, drops)
	}
	if _, err := os.Lstat(filepath.Join(dir, "Cookies")); !os.IsNotExist(err) {
		t.Fatal("a restore after start wrote the profile")
	}
	b2, _, k2, _ := profileBrowser(t)
	k2.in = k.in
	if _, err := b2.restoreProfile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := b2.restoreProfile(context.Background()); err == nil {
		t.Fatal("a second restore accepted")
	}
}

// Negative: a restore with an escaping entry fails and leaves the profile
// folder empty.
func TestProfileRestoreFailureEmptiesFolder(t *testing.T) {
	b, _, k, dir := profileBrowser(t)
	k.in = tarOf(t, &tar.Header{Typeflag: tar.TypeReg, Name: "Cookies", Size: 1, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeSymlink, Name: "Default", Linkname: "/etc"})
	if _, err := b.restoreProfile(context.Background()); err == nil {
		t.Fatal("a tar with a link accepted")
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 0 {
		t.Fatalf("profile folder after a failed restore: %v %v", entries, err)
	}
}

// After the run ended the host can still save the profile, and nothing else.
func TestProfileSaveAfterRunEnded(t *testing.T) {
	b, _, k, dir := profileBrowser(t)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "Local State"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	b.Stop()
	h := connectHost(t, b)
	h.send(proto.BrowserAction{Kind: "new"})
	h.send(proto.BrowserProfile{Action: "save"})
	deadline := time.Now().Add(wait)
	for {
		k.mu.Lock()
		n := k.out.Len()
		k.mu.Unlock()
		if n > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("no profile was sent")
		}
		time.Sleep(10 * time.Millisecond)
	}
	b.mu.Lock()
	gen := b.gen
	b.mu.Unlock()
	if gen != 0 {
		t.Fatal("an action after the run ended started chromium")
	}
}

// waitFile waits for a file another goroutine writes.
func waitFile(t *testing.T, p string) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for {
		if _, err := os.Stat(p); err == nil {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s never came", p)
		}
		time.Sleep(10 * time.Millisecond)
	}
}
