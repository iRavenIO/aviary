package fetch

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/x509"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/imagebuilder/internal/netcheck"
	"gitlab.com/koushamad/aviary/imagebuilder/internal/sums"
)

// testContent returns deterministic bytes that do not repeat in short runs.
func testContent(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*7 + i/251)
	}
	return b
}

var modTime = time.Date(2026, 11, 14, 0, 0, 0, 0, time.UTC)

// recorder counts requests and keeps their Range headers.
type recorder struct {
	mu     sync.Mutex
	ranges []string
	paths  []string
}

func (r *recorder) add(req *http.Request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.ranges = append(r.ranges, req.Header.Get("Range"))
	r.paths = append(r.paths, req.URL.Path)
}

func (r *recorder) count() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.ranges)
}

func (r *recorder) rangeAt(i int) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.ranges[i]
}

// newTLS starts a local test TLS server and returns a client that trusts it
// and dials with a plain dialer (the injected dialer of the tests).
func newTLS(t *testing.T, h http.Handler) (*httptest.Server, *Client) {
	t.Helper()
	srv := httptest.NewTLSServer(h)
	t.Cleanup(srv.Close)
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	d := &net.Dialer{Timeout: 5 * time.Second}
	c := &Client{HTTP: NewHTTPClient(d.DialContext, pool), Attempts: 4}
	return srv, c
}

func digestOf(b []byte) *sums.Digest {
	d := sums.Digest(sha256.Sum256(b))
	return &d
}

func want(b []byte) Want {
	return Want{SHA256: digestOf(b), MaxBytes: 1 << 30}
}

func serve(content []byte) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(w, r, "f", modTime, bytes.NewReader(content))
	}
}

func assertFile(t *testing.T, path string, content []byte) {
	t.Helper()
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, content) {
		t.Fatalf("%s: %d bytes differ from the %d expected", path, len(got), len(content))
	}
}

func assertMissing(t *testing.T, paths ...string) {
	t.Helper()
	for _, p := range paths {
		if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s exists (%v), want it removed", p, err)
		}
	}
}

func TestDownloadWhole(t *testing.T) {
	content := testContent(300_000)
	rec := &recorder{}
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rec.add(r)
		serve(content)(w, r)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	res, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(content))
	if err != nil {
		t.Fatal(err)
	}
	assertFile(t, dest, content)
	assertMissing(t, dest+PartialSuffix)
	if res.Bytes != int64(len(content)) || res.SHA256 != *digestOf(content) || res.Resumed || res.Attempts != 1 {
		t.Fatalf("result %+v", res)
	}
	if rec.rangeAt(0) != "" {
		t.Fatalf("first request sent Range %q", rec.rangeAt(0))
	}
}

func TestDownloadResumesAfterCut(t *testing.T) {
	content := testContent(512 << 10)
	const cutAt = 200 << 10
	rec := &recorder{}
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rec.add(r)
		if r.Header.Get("Range") == "" {
			// Send half the body with the full length, then cut the connection.
			w.Header().Set("Content-Length", strconv.Itoa(len(content)))
			w.Header().Set("Last-Modified", modTime.Format(http.TimeFormat))
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(content[:cutAt])
			w.(http.Flusher).Flush()
			panic(http.ErrAbortHandler)
		}
		serve(content)(w, r)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	res, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(content))
	if err != nil {
		t.Fatal(err)
	}
	assertFile(t, dest, content)
	if !res.Resumed || res.Attempts != 2 || rec.count() != 2 {
		t.Fatalf("result %+v after %d requests, want one resume", res, rec.count())
	}
	r := rec.rangeAt(1)
	var off int
	if _, err := fmtSscanRange(r, &off); err != nil || off <= 0 || off > cutAt {
		t.Fatalf("second request Range %q, want bytes=N- with 0 < N <= %d", r, cutAt)
	}
}

// fmtSscanRange reads "bytes=N-".
func fmtSscanRange(s string, off *int) (int, error) {
	const p = "bytes="
	if len(s) < len(p)+2 || s[:len(p)] != p || s[len(s)-1] != '-' {
		return 0, errors.New("not an open range")
	}
	n, err := strconv.Atoi(s[len(p) : len(s)-1])
	*off = n
	return 1, err
}

func TestDownloadResumesLeftoverPartial(t *testing.T) {
	content := testContent(100_000)
	rec := &recorder{}
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rec.add(r)
		serve(content)(w, r)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	if err := os.WriteFile(dest+PartialSuffix, content[:12345], 0o600); err != nil {
		t.Fatal(err)
	}
	res, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(content))
	if err != nil {
		t.Fatal(err)
	}
	assertFile(t, dest, content)
	if got := rec.rangeAt(0); got != "bytes=12345-" {
		t.Fatalf("Range %q, want bytes=12345-", got)
	}
	if !res.Resumed {
		t.Fatal("not marked resumed")
	}
}

func TestDownloadCompletePartial(t *testing.T) {
	content := testContent(5000)
	srv, c := newTLS(t, serve(content))
	dest := filepath.Join(t.TempDir(), "image.img")
	if err := os.WriteFile(dest+PartialSuffix, content, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(content)); err != nil {
		t.Fatal(err)
	}
	assertFile(t, dest, content)
}

func TestDownloadServerIgnoresRange(t *testing.T) {
	content := testContent(50_000)
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", strconv.Itoa(len(content)))
		_, _ = w.Write(content)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	if err := os.WriteFile(dest+PartialSuffix, []byte("stale bytes from another file"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(content)); err != nil {
		t.Fatal(err)
	}
	assertFile(t, dest, content)
}

func TestDownloadWrongChecksumRemovesFile(t *testing.T) {
	content := testContent(80_000)
	srv, c := newTLS(t, serve(content))
	dest := filepath.Join(t.TempDir(), "image.img")
	other := append([]byte{}, content...)
	other[0] ^= 0xff
	_, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(other))
	if !errors.Is(err, ErrChecksum) {
		t.Fatalf("got %v, want ErrChecksum", err)
	}
	assertMissing(t, dest, dest+PartialSuffix)
}

func TestDownloadStalePartialFailsChecksum(t *testing.T) {
	content := testContent(80_000)
	srv, c := newTLS(t, serve(content))
	dest := filepath.Join(t.TempDir(), "image.img")
	// A partial file from another version of the file: the resume mixes them.
	if err := os.WriteFile(dest+PartialSuffix, bytes.Repeat([]byte{0xaa}, 1000), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := c.Download(context.Background(), srv.URL+"/image.img", dest, want(content))
	if !errors.Is(err, ErrChecksum) {
		t.Fatalf("got %v, want ErrChecksum", err)
	}
	assertMissing(t, dest, dest+PartialSuffix)
}

func TestDownloadRefusesRedirectToHTTP(t *testing.T) {
	plain := &recorder{}
	insecure := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		plain.add(r)
		_, _ = w.Write([]byte("must not be read"))
	}))
	defer insecure.Close()
	rec := &recorder{}
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rec.add(r)
		http.Redirect(w, r, insecure.URL+"/image.img", http.StatusFound)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	_, err := c.Download(context.Background(), srv.URL+"/image.img", dest, Want{MaxBytes: 1 << 20})
	if !errors.Is(err, ErrInsecureRedirect) {
		t.Fatalf("got %v, want ErrInsecureRedirect", err)
	}
	if plain.count() != 0 {
		t.Fatalf("the HTTP server got %d requests", plain.count())
	}
	if rec.count() != 1 {
		t.Fatalf("%d requests to the HTTPS server, want 1 (no retry)", rec.count())
	}
	assertMissing(t, dest)
}

func TestDownloadFollowsRedirectToHTTPS(t *testing.T) {
	content := testContent(10_000)
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/moved" {
			http.Redirect(w, r, "/image.img", http.StatusMovedPermanently)
			return
		}
		serve(content)(w, r)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	if _, err := c.Download(context.Background(), srv.URL+"/moved", dest, want(content)); err != nil {
		t.Fatal(err)
	}
	assertFile(t, dest, content)
}

func TestDownloadRefusesRedirectLoop(t *testing.T) {
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, r.URL.Path+"x", http.StatusFound)
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	if _, err := c.Download(context.Background(), srv.URL+"/a", dest, Want{MaxBytes: 1 << 20}); !errors.Is(err, ErrTooManyRedirects) {
		t.Fatalf("got %v, want ErrTooManyRedirects", err)
	}
}

func TestDownloadRefusesHTTP(t *testing.T) {
	c := &Client{HTTP: NewHTTPClient((&net.Dialer{}).DialContext, nil)}
	dest := filepath.Join(t.TempDir(), "image.img")
	if _, err := c.Download(context.Background(), "http://127.0.0.1:1/image.img", dest, Want{MaxBytes: 1}); !errors.Is(err, ErrNotHTTPS) {
		t.Fatalf("got %v, want ErrNotHTTPS", err)
	}
	assertMissing(t, dest+PartialSuffix)
}

func TestDownloadTooLarge(t *testing.T) {
	content := testContent(10_000)
	for name, h := range map[string]http.HandlerFunc{
		"with length": serve(content),
		"chunked": func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write(content[:5000])
			w.(http.Flusher).Flush()
			_, _ = w.Write(content[5000:])
		},
	} {
		t.Run(name, func(t *testing.T) {
			srv, c := newTLS(t, h)
			dest := filepath.Join(t.TempDir(), "image.img")
			_, err := c.Download(context.Background(), srv.URL+"/image.img", dest, Want{MaxBytes: 4096})
			if !errors.Is(err, ErrTooLarge) {
				t.Fatalf("got %v, want ErrTooLarge", err)
			}
			assertMissing(t, dest, dest+PartialSuffix)
		})
	}
}

func TestDownloadStatus(t *testing.T) {
	t.Run("404 is not retried", func(t *testing.T) {
		rec := &recorder{}
		srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			rec.add(r)
			http.NotFound(w, r)
		}))
		dest := filepath.Join(t.TempDir(), "image.img")
		if _, err := c.Download(context.Background(), srv.URL+"/x", dest, Want{MaxBytes: 1 << 20}); !errors.Is(err, ErrStatus) {
			t.Fatalf("got %v, want ErrStatus", err)
		}
		if rec.count() != 1 {
			t.Fatalf("%d requests, want 1", rec.count())
		}
		assertMissing(t, dest)
	})
	t.Run("503 is retried", func(t *testing.T) {
		content := testContent(1000)
		rec := &recorder{}
		srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			rec.add(r)
			if rec.count() == 1 {
				http.Error(w, "busy", http.StatusServiceUnavailable)
				return
			}
			serve(content)(w, r)
		}))
		dest := filepath.Join(t.TempDir(), "image.img")
		if _, err := c.Download(context.Background(), srv.URL+"/x", dest, want(content)); err != nil {
			t.Fatal(err)
		}
		assertFile(t, dest, content)
	})
	t.Run("attempts run out", func(t *testing.T) {
		srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Error(w, "busy", http.StatusServiceUnavailable)
		}))
		dest := filepath.Join(t.TempDir(), "image.img")
		if _, err := c.Download(context.Background(), srv.URL+"/x", dest, Want{MaxBytes: 1 << 20}); !errors.Is(err, ErrStatus) {
			t.Fatalf("got %v, want ErrStatus", err)
		}
		assertMissing(t, dest)
	})
}

func TestDownloadCancelKeepsPartial(t *testing.T) {
	content := testContent(256 << 10)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	srv, c := newTLS(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", strconv.Itoa(len(content)))
		_, _ = w.Write(content[:100<<10])
		w.(http.Flusher).Flush()
		cancel()
		<-r.Context().Done()
	}))
	dest := filepath.Join(t.TempDir(), "image.img")
	_, err := c.Download(ctx, srv.URL+"/x", dest, want(content))
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v, want context.Canceled", err)
	}
	assertMissing(t, dest)
	if _, err := os.Stat(dest + PartialSuffix); err != nil {
		t.Fatalf("partial file not kept: %v", err)
	}
}

// TestGuardDialerRefusesLocalServer uses the product dialer. The test server
// listens on 127.0.0.1, so the guard must refuse before any request.
func TestGuardDialerRefusesLocalServer(t *testing.T) {
	rec := &recorder{}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rec.add(r)
	}))
	defer srv.Close()
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	g := &netcheck.Guard{LocalAddrs: func() ([]netip.Addr, error) { return nil, nil }}
	c := &Client{HTTP: NewHTTPClient(g.DialContext, pool), Attempts: 1}
	dest := filepath.Join(t.TempDir(), "image.img")
	_, err := c.Download(context.Background(), srv.URL+"/x", dest, Want{MaxBytes: 1 << 20})
	if !errors.Is(err, netcheck.ErrBlocked) {
		t.Fatalf("got %v, want netcheck.ErrBlocked", err)
	}
	if rec.count() != 0 {
		t.Fatalf("the server got %d requests", rec.count())
	}
}

func TestDownloadRefusesUntrustedCertificate(t *testing.T) {
	srv := httptest.NewTLSServer(serve([]byte("x")))
	defer srv.Close()
	c := &Client{HTTP: NewHTTPClient((&net.Dialer{}).DialContext, x509.NewCertPool()), Attempts: 1}
	dest := filepath.Join(t.TempDir(), "image.img")
	if _, err := c.Download(context.Background(), srv.URL+"/x", dest, Want{MaxBytes: 1 << 20}); err == nil {
		t.Fatal("a server with an untrusted certificate was accepted")
	}
	assertMissing(t, dest)
}

func TestParseContentRange(t *testing.T) {
	if s, e, err := parseContentRange("bytes 10-99/100"); err != nil || s != 10 || e != 99 {
		t.Fatalf("got %d %d %v", s, e, err)
	}
	for _, v := range []string{"", "bytes 10-99", "items 1-2/3", "bytes x-1/2", "bytes 5-4/9", "bytes -1-4/9"} {
		if _, _, err := parseContentRange(v); err == nil {
			t.Errorf("%q parsed", v)
		}
	}
	if n, ok := parseUnsatisfiedRange("bytes */42"); !ok || n != 42 {
		t.Fatalf("got %d %v", n, ok)
	}
	if _, ok := parseUnsatisfiedRange("bytes 1-2/3"); ok {
		t.Fatal("a satisfied range parsed as unsatisfied")
	}
}
