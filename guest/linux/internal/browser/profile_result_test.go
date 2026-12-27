package browser

import (
	"archive/tar"
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The profile transfer result: ok with the byte count, or the error.
func TestProfileResult(t *testing.T) {
	ok := ProfileResult("save", 1024, nil)
	if ok.Method != ProfileMethod || ok.Detail != "save ok 1024" || ok.Validate() != nil {
		t.Fatalf("ok result %+v", ok)
	}
	bad := ProfileResult("restore", 0, errors.New("profile restore: entry \"../x\" is refused\nmore"))
	if !strings.HasPrefix(bad.Detail, "restore failed: ") || strings.Contains(bad.Detail, "\n") || bad.Validate() != nil {
		t.Fatalf("failed result %+v", bad)
	}
}

// The save reports the bytes it sent.
func TestProfileSaveCountsBytes(t *testing.T) {
	b, _, k, _ := profileBrowser(t)
	n, err := b.saveProfile(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if n == 0 || n != int64(k.out.Len()) {
		t.Fatalf("counted %d, sent %d", n, k.out.Len())
	}
}

// Negative: a tar from the host restores only the
// allow-listed parts; extensions and preferences a guest planted are left out.
func TestUnpackProfileOnlyAllowList(t *testing.T) {
	in := tarOf(t,
		&tar.Header{Typeflag: tar.TypeDir, Name: "Default/", Mode: 0o700},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Cookies", Size: 3, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Preferences", Size: 3, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Secure Preferences", Size: 3, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeDir, Name: "Default/Extensions/", Mode: 0o700},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Extensions/evil/manifest.json", Size: 3, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Local State", Size: 3, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Local Storage/leveldb/x", Size: 3, Mode: 0o600},
		&tar.Header{Typeflag: tar.TypeReg, Name: "Default/Cookies-evil", Size: 3, Mode: 0o600})
	dst := t.TempDir()
	if err := UnpackProfile(bytes.NewReader(in), dst, -1, -1); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"Default/Cookies", "Default/Local Storage/leveldb/x"} {
		if _, err := os.Stat(filepath.Join(dst, p)); err != nil {
			t.Fatalf("%s not restored: %v", p, err)
		}
	}
	for _, p := range []string{"Default/Preferences", "Default/Secure Preferences", "Default/Extensions",
		"Local State", "Default/Cookies-evil"} {
		if _, err := os.Lstat(filepath.Join(dst, p)); !os.IsNotExist(err) {
			t.Fatalf("%s was restored", p)
		}
	}
}

// Negative: after browserProfile "off" Chromium never
// starts, the agent gets the clear refusal, and the save is refused.
func TestProfileOffRefusesAgentsAndSave(t *testing.T) {
	b, f, k, _ := profileBrowser(t)
	h := connectHost(t, b)
	h.send(proto.BrowserProfile{Action: "off"})
	h.send(proto.BrowserLock{Epoch: 1}) // a sync point
	for i := 0; !b.isOff(); i++ {
		if i > 2000 {
			t.Fatal("off was not taken")
		}
		time.Sleep(5 * time.Millisecond)
	}
	if err := b.Start(context.Background()); !errors.Is(err, errOff) {
		t.Fatalf("start: %v", err)
	}
	srv := httptest.NewServer(b.Handler(nil))
	defer srv.Close()
	resp, err := http.Get(srv.URL + "/json/version")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable || !strings.Contains(string(body), OffMessage) {
		t.Fatalf("agent got %d %q", resp.StatusCode, body)
	}
	if _, err := b.saveProfile(context.Background()); err == nil {
		t.Fatal("a save after off was taken")
	}
	if k.out.Len() != 0 {
		t.Fatal("profile bytes were sent after off")
	}
	b.mu.Lock()
	gen := b.gen
	b.mu.Unlock()
	if gen != 0 || f == nil {
		t.Fatal("chromium started after off")
	}
}
