package regcache

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

const testToken = "tok-secret-1"

// fake is a Docker Hub stand-in: anonymous token flow, tags, manifests, blobs.
type fake struct {
	srv *httptest.Server

	mu         sync.Mutex
	realm      string            // realm put in the challenge; "" means its own /token
	tags       map[string]string // "repo:tag" -> digest
	manifests  map[string][]byte // digest -> bytes
	mtype      string
	blobs      map[string][]byte // digest -> bytes served
	redirectTo string            // base URL a blob GET is redirected to
	shortBy    int               // announce this many more bytes than sent
	hold       chan struct{}     // when set, blob GETs wait for it
	// owners, when set, limits each blob to the repositories listed for
	// it ("repo@digest"); another repository gets 404.
	owners map[string]bool

	down         atomic.Bool
	blobGets     atomic.Int64
	blobHeads    atomic.Int64
	inflight     atomic.Int64 // blob GETs being answered
	maxInflight  atomic.Int64
	cancelled    atomic.Int64 // blob GETs the cache hung up on
	manifestGets atomic.Int64
	heads        atomic.Int64
	tokens       atomic.Int64
	sawBearer    atomic.Int64
}

func newFake(t *testing.T) *fake {
	f := &fake{
		tags:      map[string]string{},
		manifests: map[string][]byte{},
		blobs:     map[string][]byte{},
		mtype:     "application/vnd.oci.image.manifest.v1+json",
	}
	f.srv = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fake) serve(w http.ResponseWriter, r *http.Request) {
	if f.down.Load() {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	if r.URL.Path == "/token" {
		f.tokens.Add(1)
		_ = json.NewEncoder(w).Encode(map[string]any{"token": testToken, "expires_in": 300})
		return
	}
	if r.Header.Get("Authorization") != "Bearer "+testToken {
		f.mu.Lock()
		realm := f.realm
		f.mu.Unlock()
		if realm == "" {
			realm = f.srv.URL + "/token"
		}
		w.Header().Set("WWW-Authenticate",
			fmt.Sprintf(`Bearer realm=%q,service="registry.test",scope="repository:x:pull,push"`, realm))
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	f.sawBearer.Add(1)
	rest := strings.TrimPrefix(r.URL.Path, "/v2/")
	f.mu.Lock()
	defer f.mu.Unlock()
	if i := strings.LastIndex(rest, "/manifests/"); i >= 0 {
		repo, ref := rest[:i], rest[i+len("/manifests/"):]
		d := ref
		if !ValidDigest(ref) {
			d = f.tags[repo+":"+ref]
		}
		b, ok := f.manifests[d]
		if f.owners != nil && ValidDigest(ref) && !f.owners[repo+"@"+ref] {
			ok = false
		}
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", f.mtype)
		w.Header().Set("Content-Length", strconv.Itoa(len(b)))
		if r.Method == http.MethodHead {
			f.heads.Add(1)
			w.Header().Set("Docker-Content-Digest", d)
			return
		}
		f.manifestGets.Add(1)
		_, _ = w.Write(b)
		return
	}
	if i := strings.LastIndex(rest, "/blobs/"); i >= 0 {
		d := rest[i+len("/blobs/"):]
		if r.Method == http.MethodHead {
			f.blobHeads.Add(1)
		} else {
			f.blobGets.Add(1)
		}
		if f.owners != nil && !f.owners[rest[:i]+"@"+d] {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if f.redirectTo != "" {
			w.Header().Set("Location", f.redirectTo+"/cdn/"+d+"?sig=x")
			w.WriteHeader(http.StatusTemporaryRedirect)
			return
		}
		b, ok := f.blobs[d]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		hold := f.hold
		f.mu.Unlock()
		for n := f.inflight.Add(1); ; {
			if m := f.maxInflight.Load(); n <= m || f.maxInflight.CompareAndSwap(m, n) {
				break
			}
		}
		if hold != nil {
			select {
			case <-hold:
			case <-r.Context().Done():
				f.inflight.Add(-1)
				f.cancelled.Add(1)
				f.mu.Lock()
				return
			}
		}
		f.inflight.Add(-1)
		f.mu.Lock()
		w.Header().Set("Content-Length", strconv.Itoa(len(b)+f.shortBy))
		_, _ = w.Write(b)
		return
	}
	w.WriteHeader(http.StatusNotFound)
}

// counting is a plain server that records each request and its auth header.
type counting struct {
	srv      *httptest.Server
	hits     atomic.Int64
	withAuth atomic.Int64
	body     []byte
}

func newCounting(t *testing.T, body []byte) *counting {
	c := &counting{body: body}
	c.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c.hits.Add(1)
		if r.Header.Get("Authorization") != "" {
			c.withAuth.Add(1)
		}
		if strings.HasSuffix(r.URL.Path, "/token") {
			_ = json.NewEncoder(w).Encode(map[string]string{"token": "evil"})
			return
		}
		_, _ = w.Write(c.body)
	}))
	t.Cleanup(c.srv.Close)
	return c
}

type env struct {
	s        *Server
	c        *Counters
	root     string
	parent   string
	allowCDN string
}

func newEnv(t *testing.T, f *fake, cdnHost string, maxBlob int64) *env {
	t.Helper()
	parent := t.TempDir()
	root := filepath.Join(parent, "cache")
	st, err := OpenStore(root)
	if err != nil {
		t.Fatal(err)
	}
	c := &Counters{}
	up := NewUpstream(UpstreamConfig{
		Base:  f.srv.URL,
		Realm: f.srv.URL + "/token",
		RedirectAllowed: func(u *url.URL) bool {
			return cdnHost != "" && u.Host == cdnHost
		},
	}, c)
	s := NewServer(Config{Store: st, Upstream: up, Counters: c, MaxBlobBytes: maxBlob,
		FreeBytes: func(string) (int64, error) { return 1 << 50, nil }})
	return &env{s: s, c: c, root: root, parent: parent, allowCDN: cdnHost}
}

func (e *env) do(method, target string) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(method, target, nil)
	e.s.ServeHTTP(rec, req)
	return rec
}

func digest(b []byte) string { return digestOf(b) }

func countFiles(t *testing.T, dir string) int {
	t.Helper()
	n := 0
	_ = filepath.WalkDir(dir, func(_ string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			n++
		}
		return nil
	})
	return n
}

func TestBaseEndpoint(t *testing.T) {
	e := newEnv(t, newFake(t), "", 0)
	rec := e.do(http.MethodGet, "/v2/")
	if rec.Code != 200 || rec.Header().Get("Docker-Distribution-API-Version") != "registry/2.0" {
		t.Fatalf("got %d %v", rec.Code, rec.Header())
	}
}

func TestBlobMissThenHit(t *testing.T) {
	f := newFake(t)
	blob := []byte("layer bytes")
	d := digest(blob)
	f.blobs[d] = blob
	e := newEnv(t, f, "", 0)

	for i := range 2 {
		rec := e.do(http.MethodGet, "/v2/python/blobs/"+d)
		if rec.Code != 200 || rec.Body.String() != string(blob) {
			t.Fatalf("pull %d: %d %q", i, rec.Code, rec.Body.String())
		}
		if rec.Header().Get("Docker-Content-Digest") != d {
			t.Fatalf("digest header %q", rec.Header().Get("Docker-Content-Digest"))
		}
	}
	if f.blobGets.Load() != 1 || e.c.BlobGets.Load() != 1 {
		t.Fatalf("upstream blob GETs = %d/%d, want 1", f.blobGets.Load(), e.c.BlobGets.Load())
	}
	if f.tokens.Load() != 1 {
		t.Fatalf("token fetches %d, want 1 (cached)", f.tokens.Load())
	}
	if _, err := os.Stat(filepath.Join(e.root, "blobs", "sha256", digestHex(d))); err != nil {
		t.Fatal(err)
	}
	// HEAD of a cached blob answers headers only, no upstream.
	rec := e.do(http.MethodHead, "/v2/library/python/blobs/"+d)
	if rec.Code != 200 || rec.Body.Len() != 0 || rec.Header().Get("Content-Length") != strconv.Itoa(len(blob)) {
		t.Fatalf("head: %d %d", rec.Code, rec.Body.Len())
	}
	if f.blobGets.Load() != 1 {
		t.Fatal("HEAD of a cached blob went upstream")
	}
}

// Negative: content that does not hash to the digest is refused and never
// stored, and no partial file remains.
func TestBlobDigestMismatchNotCached(t *testing.T) {
	f := newFake(t)
	d := digest([]byte("the real layer"))
	f.blobs[d] = []byte("a hostile layer")
	e := newEnv(t, f, "", 0)
	for range 2 {
		if rec := e.do(http.MethodGet, "/v2/python/blobs/"+d); rec.Code != http.StatusBadGateway {
			t.Fatalf("status %d, want 502", rec.Code)
		}
	}
	if f.blobGets.Load() != 2 {
		t.Fatalf("blob GETs %d, want 2 (nothing cached)", f.blobGets.Load())
	}
	if n := countFiles(t, filepath.Join(e.root, "blobs")) + countFiles(t, filepath.Join(e.root, "tmp")); n != 0 {
		t.Fatalf("%d files left after a mismatch", n)
	}
}

// Negative: a body shorter than its Content-Length is not stored.
func TestBlobTruncatedNotCached(t *testing.T) {
	f := newFake(t)
	blob := []byte("complete layer")
	d := digest(blob)
	f.blobs[d] = blob[:5]
	f.shortBy = len(blob) - 5
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/python/blobs/"+d); rec.Code != http.StatusBadGateway {
		t.Fatalf("status %d, want 502", rec.Code)
	}
	if n := countFiles(t, filepath.Join(e.root, "blobs")) + countFiles(t, filepath.Join(e.root, "tmp")); n != 0 {
		t.Fatalf("%d files left", n)
	}
}

// Negative: a blob over the size limit is refused.
func TestBlobTooLarge(t *testing.T) {
	f := newFake(t)
	blob := []byte("0123456789ab")
	d := digest(blob)
	f.blobs[d] = blob
	e := newEnv(t, f, "", 10)
	if rec := e.do(http.MethodGet, "/v2/python/blobs/"+d); rec.Code != http.StatusBadGateway {
		t.Fatalf("status %d, want 502", rec.Code)
	}
	if countFiles(t, filepath.Join(e.root, "blobs")) != 0 {
		t.Fatal("over-long blob stored")
	}
}

// Negative: names, tags and digests that could leave the cache folder are
// refused before any upstream request or file access.
func TestTraversalRefused(t *testing.T) {
	f := newFake(t)
	e := newEnv(t, f, "", 0)
	hex64 := strings.Repeat("a", 64)
	paths := []string{
		"/v2/../../etc/manifests/latest",
		"/v2/a/../b/manifests/latest",
		"/v2/./a/manifests/latest",
		"/v2//a/manifests/latest",
		"/v2/a/manifests/../../../../tmp/x",
		"/v2/a/manifests/..",
		"/v2/a/manifests/.hidden",
		"/v2/library/python/manifests/..%2f..%2fx",
		"/v2/..%2f..%2fetc/manifests/latest",
		"/v2/library/python/blobs/sha256:../../x",
		"/v2/library/python/blobs/sha256:" + hex64 + "/../x",
		"/v2/library/python/blobs/sha512:" + hex64,
		"/v2/library/python/blobs/sha256:" + strings.ToUpper(hex64),
		"/v2/library/python/blobs/latest",
		"/v2/Upper/manifests/latest",
		"/v2/a/_tags/manifests/latest",
		"/v2/" + strings.Repeat("a", 256) + "/manifests/latest",
		"/v2/a/manifests/" + strings.Repeat("t", 129),
	}
	for _, p := range paths {
		rec := e.do(http.MethodGet, p)
		if rec.Code != http.StatusBadRequest && rec.Code != http.StatusNotFound {
			t.Errorf("%s: status %d, want 400 or 404", p, rec.Code)
		}
	}
	if n := e.c.Requests.Load(); n != 0 {
		t.Fatalf("%d upstream requests for refused paths", n)
	}
	entries, _ := os.ReadDir(e.parent)
	if len(entries) != 1 {
		t.Fatalf("files outside the cache root: %v", entries)
	}
	if n := countFiles(t, e.root); n != 0 {
		t.Fatalf("%d files written for refused paths", n)
	}
}

// Negative: a challenge that names another realm is refused and that realm
// is never contacted.
func TestWrongRealmRefused(t *testing.T) {
	f := newFake(t)
	evil := newCounting(t, nil)
	f.realm = evil.srv.URL + "/token"
	blob := []byte("x")
	f.blobs[digest(blob)] = blob
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/python/blobs/"+digest(blob)); rec.Code != http.StatusBadGateway {
		t.Fatalf("status %d, want 502", rec.Code)
	}
	if evil.hits.Load() != 0 {
		t.Fatal("the cache asked a realm that was not allowed")
	}
	if f.sawBearer.Load() != 0 {
		t.Fatal("a token reached the registry")
	}
}

// Negative: the bearer token goes to the registry only, never to the host a
// blob is redirected to.
func TestTokenNotSentToRedirectHost(t *testing.T) {
	blob := []byte("cdn layer")
	cdn := newCounting(t, blob)
	f := newFake(t)
	f.redirectTo = cdn.srv.URL
	cdnURL, _ := url.Parse(cdn.srv.URL)
	e := newEnv(t, f, cdnURL.Host, 0)
	rec := e.do(http.MethodGet, "/v2/python/blobs/"+digest(blob))
	if rec.Code != 200 || rec.Body.String() != string(blob) {
		t.Fatalf("got %d %q", rec.Code, rec.Body.String())
	}
	if f.sawBearer.Load() != 1 {
		t.Fatalf("registry saw bearer %d times, want 1", f.sawBearer.Load())
	}
	if cdn.hits.Load() != 1 || cdn.withAuth.Load() != 0 {
		t.Fatalf("cdn hits %d, with Authorization %d", cdn.hits.Load(), cdn.withAuth.Load())
	}
}

// Negative: a redirect to a host that is not allowed is not followed.
func TestRedirectToOtherHostRefused(t *testing.T) {
	blob := []byte("cdn layer")
	other := newCounting(t, blob)
	f := newFake(t)
	f.redirectTo = other.srv.URL
	e := newEnv(t, f, "cdn.allowed.test", 0)
	if rec := e.do(http.MethodGet, "/v2/python/blobs/"+digest(blob)); rec.Code != http.StatusBadGateway {
		t.Fatalf("status %d, want 502", rec.Code)
	}
	if other.hits.Load() != 0 {
		t.Fatal("followed a redirect to a host that is not allowed")
	}
}

func TestDockerRedirect(t *testing.T) {
	for raw, want := range map[string]bool{
		"https://production.cloudflare.docker.com/x":    true,
		"https://production.cloudfront.docker.com/x":    true,
		"https://PRODUCTION.cloudflare.docker.com/x":    false,
		"https://registry-1.docker.io/x":                false,
		"https://other.docker.com/x":                    false,
		"https://x.production.cloudflare.docker.com/x":  false,
		"https://u@production.cloudflare.docker.com/x":  false,
		"http://production.cloudflare.docker.com/x":     false,
		"https://docker.com.evil.test/x":                false,
		"https://evildocker.com/x":                      false,
		"https://production.cloudflare.docker.com:8443": false,
	} {
		u, _ := url.Parse(raw)
		if DockerRedirect(u) != want {
			t.Errorf("%s: got %v", raw, !want)
		}
	}
}

// Negative: the mirror is read-only.
func TestWriteMethodsRefused(t *testing.T) {
	f := newFake(t)
	e := newEnv(t, f, "", 0)
	for _, m := range []string{http.MethodPut, http.MethodPost, http.MethodPatch, http.MethodDelete} {
		for _, p := range []string{"/v2/python/manifests/latest", "/v2/python/blobs/uploads/"} {
			if rec := e.do(m, p); rec.Code != http.StatusMethodNotAllowed {
				t.Errorf("%s %s: %d", m, p, rec.Code)
			}
		}
	}
	if e.c.Requests.Load() != 0 {
		t.Fatal("a write request went upstream")
	}
}

func TestConcurrentSameBlobFetchedOnce(t *testing.T) {
	f := newFake(t)
	blob := []byte(strings.Repeat("layer", 10000))
	d := digest(blob)
	f.blobs[d] = blob
	f.hold = make(chan struct{})
	e := newEnv(t, f, "", 0)

	const n = 16
	var started, done sync.WaitGroup
	codes := make([]int, n)
	bodies := make([]string, n)
	started.Add(n)
	done.Add(n)
	for i := range n {
		go func() {
			defer done.Done()
			started.Done()
			rec := e.do(http.MethodGet, "/v2/python/blobs/"+d)
			codes[i], bodies[i] = rec.Code, rec.Body.String()
		}()
	}
	started.Wait()
	close(f.hold)
	done.Wait()
	for i := range n {
		if codes[i] != 200 || bodies[i] != string(blob) {
			t.Fatalf("client %d: %d, %d bytes", i, codes[i], len(bodies[i]))
		}
	}
	if f.blobGets.Load() != 1 {
		t.Fatalf("upstream blob GETs %d, want 1", f.blobGets.Load())
	}
}

func TestTagRevalidation(t *testing.T) {
	f := newFake(t)
	m1 := []byte(`{"schemaVersion":2,"v":1}`)
	m2 := []byte(`{"schemaVersion":2,"v":2}`)
	f.manifests[digest(m1)] = m1
	f.manifests[digest(m2)] = m2
	f.tags["library/python:3.12"] = digest(m1)
	e := newEnv(t, f, "", 0)

	get := func() *httptest.ResponseRecorder {
		return e.do(http.MethodGet, "/v2/library/python/manifests/3.12")
	}
	if rec := get(); rec.Code != 200 || rec.Body.String() != string(m1) {
		t.Fatalf("first: %d %q", rec.Code, rec.Body.String())
	}
	// Same tag again: one HEAD, no manifest GET.
	if rec := get(); rec.Code != 200 || rec.Header().Get("Docker-Content-Digest") != digest(m1) {
		t.Fatalf("second: %d", rec.Code)
	}
	if f.manifestGets.Load() != 1 || f.heads.Load() != 2 {
		t.Fatalf("gets %d heads %d, want 1 and 2", f.manifestGets.Load(), f.heads.Load())
	}
	// The tag moves upstream: the cache follows.
	f.mu.Lock()
	f.tags["library/python:3.12"] = digest(m2)
	f.mu.Unlock()
	if rec := get(); rec.Code != 200 || rec.Body.String() != string(m2) {
		t.Fatalf("moved: %d %q", rec.Code, rec.Body.String())
	}
	// Upstream down: the last digest seen is served from the cache.
	f.down.Store(true)
	if rec := get(); rec.Code != 200 || rec.Body.String() != string(m2) {
		t.Fatalf("offline: %d %q", rec.Code, rec.Body.String())
	}
	// By digest: served from the cache with no upstream request.
	before := e.c.Requests.Load()
	rec := e.do(http.MethodGet, "/v2/library/python/manifests/"+digest(m1))
	if rec.Code != 200 || rec.Header().Get("Content-Type") != f.mtype || e.c.Requests.Load() != before {
		t.Fatalf("by digest: %d %q", rec.Code, rec.Header().Get("Content-Type"))
	}
	// An unknown tag while upstream is down: no cached answer.
	if rec := e.do(http.MethodGet, "/v2/library/python/manifests/other"); rec.Code != http.StatusBadGateway {
		t.Fatalf("unknown offline tag: %d", rec.Code)
	}
}

// Negative: a manifest by digest whose bytes hash to something else.
func TestManifestDigestMismatch(t *testing.T) {
	f := newFake(t)
	want := digest([]byte("the manifest asked for"))
	f.manifests[want] = []byte(`{"schemaVersion":2}`)
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/python/manifests/"+want); rec.Code != http.StatusBadGateway {
		t.Fatalf("status %d, want 502", rec.Code)
	}
	if n := countFiles(t, filepath.Join(e.root, "manifests")); n > 0 {
		// The .type file may have been written; the manifest itself must not.
		if _, err := os.Stat(filepath.Join(e.root, "manifests", "sha256", digestHex(want))); err == nil {
			t.Fatal("mismatched manifest stored")
		}
	}
}

// Negative: a manifest over 4 MiB, and one of a media type not allowed.
func TestManifestLimits(t *testing.T) {
	f := newFake(t)
	big := []byte(`{"pad":"` + strings.Repeat("a", MaxManifestBytes) + `"}`)
	f.manifests[digest(big)] = big
	f.tags["library/python:big"] = digest(big)
	small := []byte(`{"schemaVersion":2}`)
	f.manifests[digest(small)] = small
	f.tags["library/python:html"] = digest(small)
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/python/manifests/big"); rec.Code != http.StatusBadGateway {
		t.Fatalf("big: %d", rec.Code)
	}
	f.mu.Lock()
	f.mtype = "text/html"
	f.mu.Unlock()
	if rec := e.do(http.MethodGet, "/v2/python/manifests/html"); rec.Code != http.StatusBadGateway {
		t.Fatalf("html: %d", rec.Code)
	}
	if _, ok := e.s.cfg.Store.TagDigest("library/python", "big"); ok {
		t.Fatal("tag of a refused manifest recorded")
	}
}

func TestStatsLoopbackOnly(t *testing.T) {
	e := newEnv(t, newFake(t), "", 0)
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/_aviary/stats", nil) // RemoteAddr 192.0.2.1
	e.s.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("remote stats: %d", rec.Code)
	}
	rec = httptest.NewRecorder()
	req.RemoteAddr = "127.0.0.1:5555"
	e.s.ServeHTTP(rec, req)
	var m map[string]int64
	if rec.Code != 200 || json.Unmarshal(rec.Body.Bytes(), &m) != nil {
		t.Fatalf("loopback stats: %d", rec.Code)
	}
	if _, ok := m["blob_gets"]; !ok {
		t.Fatal(m)
	}
}

func TestParseChallenge(t *testing.T) {
	s, p := ParseChallenge(`Bearer realm="https://auth.docker.io/token",service="registry.docker.io",scope="repository:a/b:pull,push"`)
	if s != "Bearer" || p["realm"] != DefaultRealm || p["scope"] != "repository:a/b:pull,push" || p["service"] != "registry.docker.io" {
		t.Fatalf("%s %v", s, p)
	}
	// A second realm cannot override the first.
	_, p = ParseChallenge(`Bearer realm="https://auth.docker.io/token",realm="https://evil.test/"`)
	if p["realm"] != DefaultRealm {
		t.Fatal(p)
	}
	_, p = ParseChallenge(`Bearer realm="https://auth.docker.io/token`)
	if p["realm"] != "" {
		t.Fatal("unterminated quote accepted")
	}
}

func TestNames(t *testing.T) {
	for in, want := range map[string]string{
		"python":           "library/python",
		"library/python":   "library/python",
		"a.b/c__d/e-f---g": "a.b/c__d/e-f---g",
		"..":               "",
		"a/../b":           "",
		"a//b":             "",
		"a/":               "",
		"A":                "",
		"a/_tags":          "",
		"a..b":             "",
		"":                 "",
	} {
		got, err := NormalizeName(in)
		if (err != nil) != (want == "") || got != want {
			t.Errorf("%q: got %q %v", in, got, err)
		}
	}
}
