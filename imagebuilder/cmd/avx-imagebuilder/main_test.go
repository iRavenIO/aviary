package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"gitlab.com/koushamad/aviary/imagebuilder/internal/fetch"
)

const fixtureSig = "fixture detached signature"

type fakeVerifier struct{ signed []byte }

func (f fakeVerifier) VerifyDetached(signed, sig []byte) error {
	if !bytes.Equal(signed, f.signed) || string(sig) != fixtureSig {
		return errors.New("bad signature")
	}
	return nil
}

// fixtureServer serves a release folder from a local test TLS server.
func fixtureServer(t *testing.T) (deps, []byte, *atomic.Int32) {
	t.Helper()
	image := bytes.Repeat([]byte("fixture image "), 10000)
	d := sha256.Sum256(image)
	sums := []byte(hex.EncodeToString(d[:]) + " *fixture.img\n")
	var hits atomic.Int32
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		switch r.URL.Path {
		case "/noble/20261114/SHA256SUMS":
			_, _ = w.Write(sums)
		case "/noble/20261114/SHA256SUMS.gpg":
			_, _ = w.Write([]byte(fixtureSig))
		case "/noble/20261114/fixture.img":
			_, _ = w.Write(image)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	return deps{
		source:   fetch.Source{BaseURL: srv.URL + "/noble/", Release: "20261114", Image: "fixture.img"},
		verifier: fakeVerifier{signed: sums},
		dial:     (&net.Dialer{}).DialContext,
		roots:    pool,
	}, image, &hits
}

// events parses stderr as JSON lines and returns the msg of each.
func events(t *testing.T, stderr string) []map[string]any {
	t.Helper()
	var out []map[string]any
	sc := bufio.NewScanner(strings.NewReader(stderr))
	for sc.Scan() {
		var m map[string]any
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			t.Fatalf("stderr line is not JSON: %q", sc.Text())
		}
		if m["helper"] != name {
			t.Fatalf("event without helper name: %q", sc.Text())
		}
		out = append(out, m)
	}
	return out
}

func hasEvent(evs []map[string]any, msg string) map[string]any {
	for _, e := range evs {
		if e["msg"] == msg {
			return e
		}
	}
	return nil
}

func TestVersion(t *testing.T) {
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"version"}, &out, &errOut, deps{}); code != exitOK {
		t.Fatalf("exit code %d", code)
	}
	if got, want := out.String(), "avx-imagebuilder 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestUsageErrors(t *testing.T) {
	for _, args := range [][]string{nil, {"nonsense"}, {"fetch"}, {"fetch", "-dir"}, {"fetch", "-dir", "/x", "extra"}} {
		var out, errOut bytes.Buffer
		if code := run(context.Background(), args, &out, &errOut, deps{}); code != exitUsage {
			t.Errorf("%q: exit code %d, want %d", args, code, exitUsage)
		}
	}
}

func TestConvertAndSeedNotBuilt(t *testing.T) {
	for _, cmd := range []string{"convert", "seed"} {
		var out, errOut bytes.Buffer
		if code := run(context.Background(), []string{cmd}, &out, &errOut, deps{}); code != exitFailure {
			t.Errorf("%s: exit code %d, want %d", cmd, code, exitFailure)
		}
		if hasEvent(events(t, errOut.String()), "command.unavailable") == nil {
			t.Errorf("%s: no command.unavailable event in %q", cmd, errOut.String())
		}
	}
}

// TestProductHasNoVerifier records that the product has no signature check
// yet (task 25 adds it), so its fetch can never mark a download verified.
func TestProductHasNoVerifier(t *testing.T) {
	d := productDeps()
	if d.verifier != nil {
		t.Fatal("productDeps has a verifier; update this test with task 25")
	}
	if d.dial == nil || d.roots != nil || d.source != fetch.Pinned {
		t.Fatalf("product deps %+v", d)
	}
	dir := filepath.Join(t.TempDir(), "dl")
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"fetch", "-dir", dir}, &out, &errOut, d); code == exitOK {
		t.Fatal("product fetch without a verifier exited 0")
	}
	if _, err := os.Stat(filepath.Join(dir, fetch.MarkerName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker exists: %v", err)
	}
}

func TestFetchWithoutVerifierExitsNonZero(t *testing.T) {
	d, _, hits := fixtureServer(t)
	d.verifier = nil
	dir := filepath.Join(t.TempDir(), "dl")
	var out, errOut bytes.Buffer
	code := run(context.Background(), []string{"fetch", "-dir", dir}, &out, &errOut, d)
	if code != exitFailure {
		t.Fatalf("exit code %d, want %d", code, exitFailure)
	}
	e := hasEvent(events(t, errOut.String()), "fetch.failed")
	if e == nil || !strings.Contains(e["error"].(string), "no signature verifier") || e["verified"] != false {
		t.Fatalf("no fetch.failed event naming the missing verifier in %q", errOut.String())
	}
	if hits.Load() != 0 {
		t.Fatalf("%d requests without a verifier", hits.Load())
	}
	if out.Len() != 0 {
		t.Fatalf("stdout %q, want nothing", out.String())
	}
	if _, err := os.Stat(filepath.Join(dir, fetch.MarkerName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker exists: %v", err)
	}
}

func TestFetchWithVerifier(t *testing.T) {
	d, image, _ := fixtureServer(t)
	dir := filepath.Join(t.TempDir(), "dl")
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"fetch", "-dir", dir}, &out, &errOut, d); code != exitOK {
		t.Fatalf("exit code %d, stderr %s", code, errOut.String())
	}
	var m fetch.Marker
	if err := json.Unmarshal(out.Bytes(), &m); err != nil {
		t.Fatalf("stdout is not a marker: %v: %q", err, out.String())
	}
	d256 := sha256.Sum256(image)
	if m.SHA256 != hex.EncodeToString(d256[:]) || m.ImagePath != filepath.Join(dir, "fixture.img") {
		t.Fatalf("marker %+v", m)
	}
	evs := events(t, errOut.String())
	for _, msg := range []string{"fetch.start", "fetch.signature", "fetch.checksum", "fetch.verified"} {
		if hasEvent(evs, msg) == nil {
			t.Errorf("no %s event", msg)
		}
	}
}
