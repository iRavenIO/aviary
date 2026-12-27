package fetch

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/imagebuilder/internal/sums"
)

const (
	fixtureRelease = "20261114"
	fixtureImage   = "fixture-server-cloudimg-arm64.img"
	fixtureSig     = "fixture detached signature"
)

// fakeVerifier accepts exactly one pair of SHA256SUMS and signature.
// It stands in for package verify, which task 25 builds.
type fakeVerifier struct {
	signed []byte
	sig    []byte
	calls  int
}

func (f *fakeVerifier) VerifyDetached(signed, sig []byte) error {
	f.calls++
	if !bytes.Equal(signed, f.signed) || !bytes.Equal(sig, f.sig) {
		return errors.New("bad signature")
	}
	return nil
}

type release struct {
	image []byte
	sums  []byte
	rec   *recorder
}

func newRelease(listed []byte) *release {
	image := testContent(200_000)
	if listed == nil {
		listed = image
	}
	d := sha256.Sum256(listed)
	other := sha256.Sum256([]byte("another file"))
	s := hex.EncodeToString(other[:]) + " *fixture-server-cloudimg-arm64.manifest\n" +
		hex.EncodeToString(d[:]) + " *" + fixtureImage + "\n"
	return &release{image: image, sums: []byte(s), rec: &recorder{}}
}

func (r *release) handler() http.Handler {
	prefix := "/noble/" + fixtureRelease + "/"
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		r.rec.add(req)
		switch req.URL.Path {
		case prefix + SumsName:
			serve(r.sums)(w, req)
		case prefix + SignatureName:
			serve([]byte(fixtureSig))(w, req)
		case prefix + fixtureImage:
			serve(r.image)(w, req)
		default:
			http.NotFound(w, req)
		}
	})
}

func (r *release) requested(path string) bool {
	r.rec.mu.Lock()
	defer r.rec.mu.Unlock()
	for _, p := range r.rec.paths {
		if strings.HasSuffix(p, path) {
			return true
		}
	}
	return false
}

func fixtureSource(baseURL string) Source {
	return Source{BaseURL: baseURL + "/noble/", Release: fixtureRelease, Image: fixtureImage}
}

func TestFetchImageVerified(t *testing.T) {
	rel := newRelease(nil)
	srv, c := newTLS(t, rel.handler())
	dir := filepath.Join(t.TempDir(), "downloads", "ubuntu-24.04-arm64")
	v := &fakeVerifier{signed: rel.sums, sig: []byte(fixtureSig)}
	m, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), dir, v)
	if err != nil {
		t.Fatal(err)
	}
	assertFile(t, filepath.Join(dir, fixtureImage), rel.image)
	if m.SHA256 != sums.Digest(sha256.Sum256(rel.image)).String() || m.Bytes != int64(len(rel.image)) || m.Cached {
		t.Fatalf("marker %+v", m)
	}
	data, err := os.ReadFile(filepath.Join(dir, MarkerName))
	if err != nil {
		t.Fatal(err)
	}
	var onDisk Marker
	if err := json.Unmarshal(data, &onDisk); err != nil {
		t.Fatal(err)
	}
	if onDisk.SHA256 != m.SHA256 || onDisk.Release != fixtureRelease || onDisk.Image != fixtureImage {
		t.Fatalf("marker on disk %+v", onDisk)
	}
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o700 {
		t.Fatalf("folder mode %v, want 0700", info.Mode().Perm())
	}

	// A second fetch finds the verified download and downloads nothing.
	before := rel.rec.count()
	m2, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), dir, v)
	if err != nil {
		t.Fatal(err)
	}
	if !m2.Cached || rel.rec.count() != before {
		t.Fatalf("second fetch: cached %v, %d new requests", m2.Cached, rel.rec.count()-before)
	}

	// A changed image on disk is not trusted from the marker.
	if err := os.WriteFile(filepath.Join(dir, fixtureImage), []byte("changed"), 0o600); err != nil {
		t.Fatal(err)
	}
	m3, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), dir, v)
	if err != nil {
		t.Fatal(err)
	}
	if m3.Cached || !rel.requested(fixtureImage) {
		t.Fatal("a changed image was taken from the cache")
	}
	assertFile(t, filepath.Join(dir, fixtureImage), rel.image)
}

func TestFetchImageWithoutVerifier(t *testing.T) {
	rel := newRelease(nil)
	srv, c := newTLS(t, rel.handler())
	dir := filepath.Join(t.TempDir(), "dl")
	_, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), dir, nil)
	if !errors.Is(err, ErrNoVerifier) {
		t.Fatalf("got %v, want ErrNoVerifier", err)
	}
	if rel.rec.count() != 0 {
		t.Fatalf("%d requests without a verifier", rel.rec.count())
	}
	assertMissing(t, filepath.Join(dir, MarkerName))
}

func TestFetchImageBadSignature(t *testing.T) {
	rel := newRelease(nil)
	srv, c := newTLS(t, rel.handler())
	dir := filepath.Join(t.TempDir(), "dl")
	v := &fakeVerifier{signed: []byte("other sums"), sig: []byte(fixtureSig)}
	_, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), dir, v)
	if !errors.Is(err, ErrSignature) {
		t.Fatalf("got %v, want ErrSignature", err)
	}
	if rel.requested(fixtureImage) {
		t.Fatal("the image was downloaded before the signature passed")
	}
	assertMissing(t, filepath.Join(dir, MarkerName), filepath.Join(dir, SumsName), filepath.Join(dir, SignatureName), filepath.Join(dir, fixtureImage))
}

func TestFetchImageWrongChecksum(t *testing.T) {
	rel := newRelease([]byte("not the image"))
	srv, c := newTLS(t, rel.handler())
	dir := filepath.Join(t.TempDir(), "dl")
	v := &fakeVerifier{signed: rel.sums, sig: []byte(fixtureSig)}
	_, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), dir, v)
	if !errors.Is(err, ErrChecksum) {
		t.Fatalf("got %v, want ErrChecksum", err)
	}
	img := filepath.Join(dir, fixtureImage)
	assertMissing(t, filepath.Join(dir, MarkerName), img, img+PartialSuffix)
}

func TestFetchImageNotListed(t *testing.T) {
	rel := newRelease(nil)
	srv, c := newTLS(t, rel.handler())
	dir := filepath.Join(t.TempDir(), "dl")
	v := &fakeVerifier{signed: rel.sums, sig: []byte(fixtureSig)}
	src := fixtureSource(srv.URL)
	src.Image = "unlisted.img"
	_, err := FetchImage(context.Background(), c, src, dir, v)
	if !errors.Is(err, sums.ErrNotFound) {
		t.Fatalf("got %v, want sums.ErrNotFound", err)
	}
	assertMissing(t, filepath.Join(dir, MarkerName))
}

func TestFetchImageRefusesBadSource(t *testing.T) {
	rel := newRelease(nil)
	srv, c := newTLS(t, rel.handler())
	v := &fakeVerifier{}
	src := fixtureSource(srv.URL)
	src.Release = "current"
	if _, err := FetchImage(context.Background(), c, src, t.TempDir(), v); err == nil {
		t.Fatal("a moving folder was accepted")
	}
	if _, err := FetchImage(context.Background(), c, fixtureSource(srv.URL), "relative/dir", v); err == nil {
		t.Fatal("a relative folder was accepted")
	}
	if rel.rec.count() != 0 {
		t.Fatalf("%d requests for a refused source", rel.rec.count())
	}
}

func TestSourceValidate(t *testing.T) {
	good := Source{BaseURL: "https://cloud-images.example/noble/", Release: "20261114", Image: "a.img"}
	if err := good.Validate(); err != nil {
		t.Fatal(err)
	}
	if got := good.ImageURL(); got != "https://cloud-images.example/noble/20261114/a.img" {
		t.Fatalf("image address %q", got)
	}
	if got := good.SumsURL(); got != "https://cloud-images.example/noble/20261114/SHA256SUMS" {
		t.Fatalf("sums address %q", got)
	}
	if got := good.SignatureURL(); got != "https://cloud-images.example/noble/20261114/SHA256SUMS.gpg" {
		t.Fatalf("signature address %q", got)
	}
	for _, r := range []string{"20261114.1", "release-20261114"} {
		s := good
		s.Release = r
		if err := s.Validate(); err != nil {
			t.Errorf("release %q: %v", r, err)
		}
	}
	empty := good
	empty.Release = ""
	if err := empty.Validate(); !errors.Is(err, ErrNoRelease) {
		t.Fatalf("empty release: got %v, want ErrNoRelease", err)
	}
	for name, mutate := range map[string]func(*Source){
		"current":       func(s *Source) { s.Release = "current" },
		"release":       func(s *Source) { s.Release = "release" },
		"dotdot":        func(s *Source) { s.Release = "../20261114" },
		"slash":         func(s *Source) { s.Release = "2026/1114" },
		"short date":    func(s *Source) { s.Release = "2026111" },
		"http":          func(s *Source) { s.BaseURL = "http://cloud-images.example/noble/" },
		"no slash":      func(s *Source) { s.BaseURL = "https://cloud-images.example/noble" },
		"query":         func(s *Source) { s.BaseURL = "https://cloud-images.example/noble/?a=1" },
		"user":          func(s *Source) { s.BaseURL = "https://u@cloud-images.example/noble/" },
		"image slash":   func(s *Source) { s.Image = "a/b.img" },
		"image dotdot":  func(s *Source) { s.Image = "..img" },
		"image is sums": func(s *Source) { s.Image = SumsName },
		"image empty":   func(s *Source) { s.Image = "" },
	} {
		s := good
		mutate(&s)
		if err := s.Validate(); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// TestPinnedSource checks the product source against the pins.
func TestPinnedSource(t *testing.T) {
	if Pinned.Release != PinnedRelease {
		t.Fatal("Pinned does not use the PinnedRelease constant")
	}
	if !regexp.MustCompile(`^release-20[0-9]{6}(\.[0-9]+)?$`).MatchString(PinnedRelease) {
		t.Fatalf("%q is not a dated release folder", PinnedRelease)
	}
	want := Source{
		BaseURL: "https://cloud-images.ubuntu.com/releases/noble/",
		Release: PinnedRelease,
		Image:   "ubuntu-24.04-server-cloudimg-arm64.img",
	}
	if Pinned != want {
		t.Fatalf("Pinned = %+v, want %+v", Pinned, want)
	}
	if err := Pinned.Validate(); err != nil {
		t.Fatal(err)
	}
	if got := Pinned.ImageURL(); got != "https://cloud-images.ubuntu.com/releases/noble/"+PinnedRelease+"/ubuntu-24.04-server-cloudimg-arm64.img" {
		t.Fatalf("image address %q", got)
	}
	if got := Pinned.SignatureURL(); got != "https://cloud-images.ubuntu.com/releases/noble/"+PinnedRelease+"/SHA256SUMS.gpg" {
		t.Fatalf("signature address %q", got)
	}
}
