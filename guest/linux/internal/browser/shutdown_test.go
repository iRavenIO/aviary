package browser

import (
	"archive/tar"
	"context"
	"io"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

func (f *fakeChrome) stepsNow() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.steps)
}

// The profile is packed only after Chromium ended on Browser.close,
// so its cookie store is on disk.
func TestProfileSaveClosesChromiumFirst(t *testing.T) {
	f := newFakeChrome(t)
	dir := filepath.Join(t.TempDir(), "profile")
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}, ProfileDir: dir,
		ProfileOwner: func() (int, int, error) { return -1, -1, nil }})
	t.Cleanup(b.Stop)
	k := &fakeBulk{}
	var atPack []string
	packs := 0
	b.SetRun(RunHooks{Drop: k.drop, Transfer: func(ctx context.Context, work func(io.ReadWriter) error) error {
		packs++
		if packs == 2 { // the first transfer is the restore
			atPack = f.stepsNow()
		}
		return k.transfer(ctx, work)
	}})
	k.in = tarOf(t, &tar.Header{Typeflag: tar.TypeDir, Name: "Default/", Mode: 0o700},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Cookies", Size: 1, Mode: 0o600})
	h := connectHost(t, b)
	h.send(proto.BrowserProfile{Action: "restore"})
	waitFile(t, filepath.Join(dir, "Default/Cookies"))
	h.send(proto.BrowserLock{Epoch: 1}) // a sync point after the restore
	if err := b.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := b.saveProfile(context.Background()); err != nil {
		t.Fatal(err)
	}
	if want := []string{"close", "exit", "stop"}; !slices.Equal(atPack, want) {
		t.Fatalf("at the pack: %q, want %q", atPack, want)
	}
}

// The run's end closes Chromium the same way.
func TestStopClosesChromiumCleanly(t *testing.T) {
	b, f, _ := newTestBrowser(t)
	b.Stop()
	if got, want := f.stepsNow(), []string{"close", "exit", "stop"}; !slices.Equal(got, want) {
		t.Fatalf("steps %q, want %q", got, want)
	}
}

// A Chromium that does not end after Browser.close is stopped after
// CloseWait, not waited for.
func TestStopKillsChromiumThatHangsOnClose(t *testing.T) {
	f := newFakeChrome(t)
	f.ignoreClose = true
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}, CloseWait: 50 * time.Millisecond})
	if err := b.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	b.Stop()
	if d := time.Since(start); d < 50*time.Millisecond {
		t.Fatalf("stopped after %s, before CloseWait", d)
	}
	if got, want := f.stepsNow(), []string{"close", "stop"}; !slices.Equal(got, want) {
		t.Fatalf("steps %q, want %q", got, want)
	}
}
