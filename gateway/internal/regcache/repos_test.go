package regcache

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Negative (task K2): a blob cached for one repository is not served for
// another one that upstream says does not hold it. Once upstream confirms
// the second repository, the blob is served from the cache without a new
// download, and the confirmation is recorded.
func TestBlobOtherRepoNeedsUpstreamConfirm(t *testing.T) {
	f := newFake(t)
	blob := []byte("private layer")
	d := digest(blob)
	f.blobs[d] = blob
	f.owners = map[string]bool{"library/a@" + d: true}
	e := newEnv(t, f, "", 0)

	if rec := e.do(http.MethodGet, "/v2/a/blobs/"+d); rec.Code != 200 {
		t.Fatalf("owner: %d", rec.Code)
	}
	rec := e.do(http.MethodGet, "/v2/b/blobs/"+d)
	if rec.Code != http.StatusNotFound || strings.Contains(rec.Body.String(), string(blob)) {
		t.Fatalf("other repo: %d %q, want 404 without the bytes", rec.Code, rec.Body.String())
	}
	if rec := e.do(http.MethodHead, "/v2/b/blobs/"+d); rec.Code != http.StatusNotFound {
		t.Fatalf("other repo HEAD: %d, want 404", rec.Code)
	}
	if f.blobGets.Load() != 1 || f.blobHeads.Load() != 2 {
		t.Fatalf("gets %d heads %d, want 1 and 2", f.blobGets.Load(), f.blobHeads.Load())
	}

	f.mu.Lock()
	f.owners["library/b@"+d] = true
	f.mu.Unlock()
	for range 2 {
		if rec := e.do(http.MethodGet, "/v2/b/blobs/"+d); rec.Code != 200 || rec.Body.String() != string(blob) {
			t.Fatalf("confirmed repo: %d", rec.Code)
		}
	}
	if f.blobGets.Load() != 1 || f.blobHeads.Load() != 3 {
		t.Fatalf("gets %d heads %d, want 1 and 3 (one probe, then the index)", f.blobGets.Load(), f.blobHeads.Load())
	}
	b, err := os.ReadFile(filepath.Join(e.root, "blobs", "sha256", digestHex(d)+".repos"))
	if err != nil || string(b) != "library/a\nlibrary/b\n" {
		t.Fatalf("index %q %v", b, err)
	}
}

// Negative: with upstream down, a blob cached for repository a is still
// served for a, and refused for b, which nothing confirmed.
func TestBlobOtherRepoUpstreamDownRefused(t *testing.T) {
	f := newFake(t)
	blob := []byte("layer")
	d := digest(blob)
	f.blobs[d] = blob
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/a/blobs/"+d); rec.Code != 200 {
		t.Fatalf("fill: %d", rec.Code)
	}
	f.down.Store(true)
	if rec := e.do(http.MethodGet, "/v2/a/blobs/"+d); rec.Code != 200 {
		t.Fatalf("recorded repo: %d", rec.Code)
	}
	if rec := e.do(http.MethodGet, "/v2/b/blobs/"+d); rec.Code != http.StatusBadGateway {
		t.Fatalf("unconfirmed repo: %d, want 502", rec.Code)
	}
}

// The confirmation HEAD never follows a redirect: the registry's redirect is
// enough, and no other host is contacted for it.
func TestProbeDoesNotFollowRedirect(t *testing.T) {
	f := newFake(t)
	blob := []byte("cdn layer")
	d := digest(blob)
	cdn := newCounting(t, blob)
	f.redirectTo = cdn.srv.URL
	e := newEnv(t, f, strings.TrimPrefix(cdn.srv.URL, "http://"), 0)
	if rec := e.do(http.MethodGet, "/v2/a/blobs/"+d); rec.Code != 200 {
		t.Fatalf("fill: %d", rec.Code)
	}
	if rec := e.do(http.MethodGet, "/v2/b/blobs/"+d); rec.Code != 200 {
		t.Fatalf("other repo: %d", rec.Code)
	}
	if cdn.hits.Load() != 1 || e.c.Probes.Load() != 1 {
		t.Fatalf("cdn hits %d probes %d, want 1 and 1", cdn.hits.Load(), e.c.Probes.Load())
	}
}

// Negative: a manifest cached by digest for one repository is not served by
// digest for another that upstream does not confirm.
func TestManifestByDigestOtherRepo(t *testing.T) {
	f := newFake(t)
	m := []byte(`{"schemaVersion":2}`)
	d := digest(m)
	f.manifests[d] = m
	f.owners = map[string]bool{"library/a@" + d: true}
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/a/manifests/"+d); rec.Code != 200 {
		t.Fatalf("owner: %d", rec.Code)
	}
	if rec := e.do(http.MethodGet, "/v2/b/manifests/"+d); rec.Code != http.StatusNotFound {
		t.Fatalf("other repo: %d, want 404", rec.Code)
	}
	if f.manifestGets.Load() != 1 {
		t.Fatalf("manifest GETs %d, want 1", f.manifestGets.Load())
	}
}

// Negative: a hostile index file (lines that are not names, a path) grants
// nothing, and a repository is recorded only in normalized form.
func TestReposIndexHostile(t *testing.T) {
	st, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	d := digest([]byte("x"))
	p := st.blobPath(d) + ".repos"
	if err := os.WriteFile(p, []byte("../../etc\nLibrary/B\nlibrary/b/\n\nb\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, r := range []string{"../../etc", "Library/B", "library/b", "b"} {
		if st.BlobHasRepo(d, r) {
			t.Errorf("%q granted by a hostile line", r)
		}
	}
	if err := st.AddBlobRepo(d, "b"); err == nil {
		t.Error("a name that is not normalized was recorded")
	}
	if err := st.AddBlobRepo(d, "library/b"); err != nil || !st.BlobHasRepo(d, "library/b") {
		t.Fatalf("add: %v", err)
	}
	if err := os.WriteFile(p, []byte(strings.Repeat("library/a\n", maxReposFileBytes)), 0o600); err != nil {
		t.Fatal(err)
	}
	if st.BlobHasRepo(d, "library/a") {
		t.Error("an over-long index was read")
	}
}

// Negative: a cached manifest changed on disk is not served; the cache
// fetches it again.
func TestManifestTamperedOnDisk(t *testing.T) {
	f := newFake(t)
	m := []byte(`{"schemaVersion":2,"x":1}`)
	d := digest(m)
	f.manifests[d] = m
	e := newEnv(t, f, "", 0)
	if rec := e.do(http.MethodGet, "/v2/a/manifests/"+d); rec.Code != 200 {
		t.Fatalf("fill: %d", rec.Code)
	}
	if err := os.WriteFile(filepath.Join(e.root, "manifests", "sha256", digestHex(d)), []byte(`{"evil":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	rec := e.do(http.MethodGet, "/v2/a/manifests/"+d)
	if rec.Code != 200 || rec.Body.String() != string(m) || f.manifestGets.Load() != 2 {
		t.Fatalf("got %d %q, gets %d", rec.Code, rec.Body.String(), f.manifestGets.Load())
	}
	if err := os.WriteFile(filepath.Join(e.root, "manifests", "sha256", digestHex(d)+".type"), []byte("text/html"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := e.s.cfg.Store.ReadManifest(d); err == nil {
		t.Fatal("a manifest with a foreign type file was read")
	}
}

// Negative: a configured blob limit over 8 GiB falls back to the cap.
func TestBlobLimitCapped(t *testing.T) {
	s := NewServer(Config{MaxBlobBytes: MaxBlobBytes + 1})
	if s.cfg.MaxBlobBytes != MaxBlobBytes || MaxBlobBytes != 8<<30 {
		t.Fatalf("limit %d", s.cfg.MaxBlobBytes)
	}
}

func TestParsePath(t *testing.T) {
	d := digest([]byte("x"))
	for p, want := range map[string]error{
		"/v2/python/manifests/3.12":                      nil,
		"/v2/a/b/blobs/" + d:                             nil,
		"/v2/../etc/blobs/" + d:                          ErrName,
		"/v2/a/../b/manifests/latest":                    ErrName,
		"/v2/a/manifests/..":                             ErrTag,
		"/v2/a/manifests/../../x":                        ErrTag,
		"/v2/a/blobs/sha256:..":                          ErrDigest,
		"/v2/a/blobs/sha512:" + strings.Repeat("a", 128): ErrDigest,
		"/v2/A/manifests/latest":                         ErrName,
		"/v2/a/tags/list":                                errNoRoute,
		"/v1/a/manifests/latest":                         errNoRoute,
	} {
		if _, _, _, err := ParsePath(p); err != want {
			t.Errorf("%s: %v, want %v", p, err, want)
		}
	}
}

func TestManifestMediaType(t *testing.T) {
	for ct, ok := range map[string]bool{
		"application/vnd.oci.image.manifest.v1+json":                      true,
		"application/vnd.docker.distribution.manifest.v2+json; charset=x": true,
		"application/vnd.docker.distribution.manifest.v1+prettyjws":       false,
		"text/html": false,
		"":          false,
		"application/vnd.oci.image.index.v1+json; a": false,
	} {
		if _, got := ManifestMediaType(ct); got != ok {
			t.Errorf("%q: %v", ct, got)
		}
	}
}

// FuzzParse checks the parsers of request paths and manifest media types:
// no panic, and every accepted path builds cache paths inside the root.
func FuzzParse(f *testing.F) {
	d := digest([]byte("x"))
	for _, s := range []string{
		"/v2/python/manifests/3.12", "/v2/a/b/blobs/" + d, "/v2/../blobs/" + d,
		"/v2/a/manifests/" + d, "/v2/a/manifests/x/blobs/" + d, "/v2//manifests/a",
	} {
		f.Add(s, "application/vnd.oci.image.index.v1+json")
	}
	st := &Store{root: "/cache"}
	f.Fuzz(func(t *testing.T, p, ct string) {
		if mt, ok := ManifestMediaType(ct); ok && !manifestTypes[mt] {
			t.Fatalf("type %q accepted", mt)
		}
		repo, ref, kind, err := ParsePath(p)
		if err != nil {
			return
		}
		if n, err := NormalizeName(repo); err != nil || n != repo {
			t.Fatalf("repo %q not normalized", repo)
		}
		paths := []string{st.tagPath(repo, ref)}
		if ValidDigest(ref) {
			paths = append(paths, st.blobPath(ref), st.manifestPath(ref))
		} else if kind == KindBlob {
			t.Fatalf("blob ref %q is no digest", ref)
		}
		for _, q := range paths {
			rel, err := filepath.Rel(st.root, q)
			if err != nil || rel == ".." || strings.HasPrefix(rel, "../") || filepath.Clean(q) != q {
				t.Fatalf("path %q leaves the root", q)
			}
		}
	})
}
