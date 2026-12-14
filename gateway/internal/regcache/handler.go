package regcache

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"mime"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Size and time limits.
const (
	MaxManifestBytes = 4 << 20
	// MaxBlobBytes is the hard cap of one blob (task K2). A configured limit
	// may lower it, never raise it.
	MaxBlobBytes            = 8 << 30
	DefaultMaxBlobBytes     = MaxBlobBytes
	manifestTimeout         = 60 * time.Second
	DefaultBlobFetchTimeout = 60 * time.Minute
)

// manifestTypes are the only media types the cache stores or serves.
var manifestTypes = map[string]bool{
	"application/vnd.oci.image.manifest.v1+json":                true,
	"application/vnd.oci.image.index.v1+json":                   true,
	"application/vnd.docker.distribution.manifest.v2+json":      true,
	"application/vnd.docker.distribution.manifest.list.v2+json": true,
}

var manifestAccept = []string{
	"application/vnd.oci.image.index.v1+json",
	"application/vnd.oci.image.manifest.v1+json",
	"application/vnd.docker.distribution.manifest.list.v2+json",
	"application/vnd.docker.distribution.manifest.v2+json",
}

var (
	errNotFound    = errors.New("not found upstream")
	errUpstream    = errors.New("upstream error")
	errMediaType   = errors.New("manifest media type not allowed")
	errUnavailable = errors.New("upstream unreachable and nothing cached")
)

// Config of a Server.
type Config struct {
	Store            *Store
	Upstream         *Upstream
	Counters         *Counters
	MaxBlobBytes     int64 // 0: DefaultMaxBlobBytes
	BlobFetchTimeout time.Duration
	Log              *slog.Logger
	// MaxParallelFills bounds the blob downloads that run at once; 0 means
	// DefaultMaxParallelFills.
	MaxParallelFills int
	// MinFreeBytes is the free space the cache volume keeps: a blob fill that
	// would leave less is refused. 0 means DefaultMinFreeBytes.
	MinFreeBytes int64
	// FreeBytes reports the free space of the volume that holds a path; nil
	// means FreeBytes of this package. Tests replace it.
	FreeBytes func(string) (int64, error)
}

// Disk limits of the blob fills (review of K2, S1).
const (
	DefaultMaxParallelFills = 4
	// DefaultMinFreeBytes is 10 GiB. Spec is silent; ADR 0007 refuses a run
	// below 5 GB and pauses VMs below 2 GB, so the cache stops well above
	// both and never pushes a running VM into them.
	DefaultMinFreeBytes int64 = 10 << 30
)

var errNoSpace = errors.New("the cache volume is too full for this blob")

// Server is the HTTP handler of the cache.
type Server struct {
	cfg Config

	mu      sync.Mutex
	flights map[string]*flight
	// reserved is the sum of the sizes the running fills expect, under mu.
	reserved int64
	slots    chan struct{}
}

// flight is one blob download and the requests that wait for it. The
// download stops when the last of them hangs up.
type flight struct {
	done    chan struct{}
	err     error // set before done is closed
	waiters int   // under Server.mu
	cancel  context.CancelFunc
}

// NewServer returns the handler.
func NewServer(cfg Config) *Server {
	if cfg.MaxBlobBytes <= 0 || cfg.MaxBlobBytes > MaxBlobBytes {
		cfg.MaxBlobBytes = DefaultMaxBlobBytes
	}
	if cfg.BlobFetchTimeout <= 0 {
		cfg.BlobFetchTimeout = DefaultBlobFetchTimeout
	}
	if cfg.Log == nil {
		cfg.Log = slog.New(slog.NewJSONHandler(io.Discard, nil))
	}
	if cfg.MaxParallelFills <= 0 {
		cfg.MaxParallelFills = DefaultMaxParallelFills
	}
	if cfg.MinFreeBytes <= 0 {
		cfg.MinFreeBytes = DefaultMinFreeBytes
	}
	if cfg.FreeBytes == nil {
		cfg.FreeBytes = FreeBytes
	}
	return &Server{cfg: cfg, flights: map[string]*flight{}, slots: make(chan struct{}, cfg.MaxParallelFills)}
}

type reqCountKey struct{}

// reqStat is filled while one request is served, for its log line.
type reqStat struct {
	result   string // hit, miss, stale, refused
	upstream atomic.Int64
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	st := &reqStat{result: "-"}
	ctx := context.WithValue(r.Context(), reqCountKey{}, &st.upstream)
	rec := &statusWriter{ResponseWriter: w, code: http.StatusOK}
	s.route(rec, r.WithContext(ctx), st)
	s.cfg.Log.Info("request", "method", r.Method, "path", r.URL.Path, "status", rec.code,
		"result", st.result, "upstream", st.upstream.Load(),
		"ms", time.Since(start).Milliseconds())
}

type statusWriter struct {
	http.ResponseWriter
	code int
}

func (w *statusWriter) WriteHeader(c int) { w.code = c; w.ResponseWriter.WriteHeader(c) }

func (s *Server) route(w http.ResponseWriter, r *http.Request, st *reqStat) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		st.result = "refused"
		w.Header().Set("Allow", "GET, HEAD")
		writeErr(w, http.StatusMethodNotAllowed, "UNSUPPORTED", "read-only mirror")
		return
	}
	// An escaped path (%2F, %2E) is never a valid name or reference.
	if r.URL.RawPath != "" {
		st.result = "refused"
		writeErr(w, http.StatusBadRequest, "NAME_INVALID", "escaped path")
		return
	}
	p := r.URL.Path
	switch p {
	case "/v2/", "/v2":
		w.Header().Set("Docker-Distribution-API-Version", "registry/2.0")
		w.WriteHeader(http.StatusOK)
		return
	case "/_aviary/stats":
		s.stats(w, r)
		return
	}
	repo, ref, kind, err := ParsePath(p)
	switch {
	case errors.Is(err, errNoRoute):
		writeErr(w, http.StatusNotFound, "NOT_FOUND", "not found")
		return
	case errors.Is(err, ErrName):
		st.result = "refused"
		writeErr(w, http.StatusBadRequest, "NAME_INVALID", "invalid repository name")
		return
	case errors.Is(err, ErrDigest):
		st.result = "refused"
		writeErr(w, http.StatusBadRequest, "DIGEST_INVALID", "invalid digest")
		return
	case err != nil:
		st.result = "refused"
		writeErr(w, http.StatusBadRequest, "MANIFEST_INVALID", "invalid reference")
		return
	}
	if kind == KindBlob {
		s.serveBlob(w, r, repo, ref, st)
		return
	}
	s.serveManifest(w, r, repo, ref, st)
}

// The kinds of content ParsePath returns.
const (
	KindManifest = "manifest"
	KindBlob     = "blob"
)

var errNoRoute = errors.New("no such route")

// ParsePath reads "/v2/<name>/manifests/<ref>" or "/v2/<name>/blobs/<digest>".
// It returns the normalized repository, the reference and the kind, or an
// error: errNoRoute, ErrName, ErrDigest or ErrTag. Every part it returns has
// passed its grammar, so a path built from it stays inside the cache.
func ParsePath(p string) (repo, ref, kind string, err error) {
	if !strings.HasPrefix(p, "/v2/") {
		return "", "", "", errNoRoute
	}
	rest := p[len("/v2/"):]
	mi := strings.LastIndex(rest, "/manifests/")
	bi := strings.LastIndex(rest, "/blobs/")
	var name string
	switch {
	case mi >= 0 && mi > bi:
		name, ref, kind = rest[:mi], rest[mi+len("/manifests/"):], KindManifest
	case bi >= 0:
		name, ref, kind = rest[:bi], rest[bi+len("/blobs/"):], KindBlob
	default:
		return "", "", "", errNoRoute
	}
	repo, err = NormalizeName(name)
	if err != nil {
		return "", "", "", ErrName
	}
	if kind == KindBlob {
		if !ValidDigest(ref) {
			return "", "", "", ErrDigest
		}
		return repo, ref, kind, nil
	}
	if !ValidDigest(ref) && !ValidTag(ref) {
		return "", "", "", ErrTag
	}
	return repo, ref, kind, nil
}

func (s *Server) stats(w http.ResponseWriter, r *http.Request) {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if ip := net.ParseIP(host); err != nil || ip == nil || !ip.IsLoopback() {
		writeErr(w, http.StatusForbidden, "DENIED", "loopback only")
		return
	}
	c := s.cfg.Counters
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]int64{
		"upstream_requests": c.Requests.Load(),
		"token_fetches":     c.TokenFetches.Load(),
		"tag_heads":         c.TagHeads.Load(),
		"manifest_gets":     c.ManifestGets.Load(),
		"blob_gets":         c.BlobGets.Load(),
		"redirects":         c.RedirectFollow.Load(),
		"probes":            c.Probes.Load(),
	})
}

// ---- manifests ----

func (s *Server) serveManifest(w http.ResponseWriter, r *http.Request, repo, ref string, st *reqStat) {
	ctx, cancel := context.WithTimeout(r.Context(), manifestTimeout)
	defer cancel()
	body, mt, d, err := s.manifest(ctx, repo, ref, st)
	if err != nil {
		s.fail(w, err, st)
		return
	}
	w.Header().Set("Content-Type", mt)
	w.Header().Set("Docker-Content-Digest", d)
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodGet {
		_, _ = w.Write(body)
	}
}

func (s *Server) manifest(ctx context.Context, repo, ref string, st *reqStat) ([]byte, string, string, error) {
	if ValidDigest(ref) {
		if b, mt, err := s.cfg.Store.ReadManifest(ref); err == nil {
			if err := s.confirm(ctx, KindManifest, repo, ref); err != nil {
				st.result = "refused"
				return nil, "", "", err
			}
			st.result = "hit"
			return b, mt, ref, nil
		}
		st.result = "miss"
		b, mt, err := s.fetchManifest(ctx, repo, ref, ref)
		return b, mt, ref, err
	}
	// A tag: ask upstream where it points now; fall back to the cached
	// digest when upstream cannot answer.
	cached, haveCached := s.cfg.Store.TagDigest(repo, ref)
	d, err := s.headTag(ctx, repo, ref)
	switch {
	case errors.Is(err, errNotFound):
		return nil, "", "", err
	case err != nil:
		if haveCached {
			if b, mt, rerr := s.cfg.Store.ReadManifest(cached); rerr == nil {
				st.result = "stale"
				return b, mt, cached, nil
			}
		}
		return nil, "", "", fmt.Errorf("%w: %v", errUnavailable, err)
	}
	if d != "" {
		if b, mt, rerr := s.cfg.Store.ReadManifest(d); rerr == nil {
			st.result = "hit"
			// Upstream has just named d for this repository's tag.
			_ = s.cfg.Store.AddManifestRepo(d, repo)
			if d != cached {
				_ = s.cfg.Store.SetTag(repo, ref, d)
			}
			return b, mt, d, nil
		}
	}
	st.result = "miss"
	b, mt, err := s.fetchManifest(ctx, repo, ref, d)
	if err != nil {
		return nil, "", "", err
	}
	got := digestOf(b)
	if err := s.cfg.Store.SetTag(repo, ref, got); err != nil {
		return nil, "", "", err
	}
	return b, mt, got, nil
}

// headTag returns the digest upstream names for a tag, or "" when upstream
// answered 200 without a usable digest header.
func (s *Server) headTag(ctx context.Context, repo, tag string) (string, error) {
	s.cfg.Counters.TagHeads.Add(1)
	resp, err := s.cfg.Upstream.Do(ctx, http.MethodHead, repo, "/v2/"+repo+"/manifests/"+tag, manifestAccept)
	if err != nil {
		return "", err
	}
	drain(resp)
	switch {
	case resp.StatusCode == http.StatusNotFound:
		return "", errNotFound
	case resp.StatusCode != http.StatusOK:
		return "", fmt.Errorf("%w: status %d", errUpstream, resp.StatusCode)
	}
	d := resp.Header.Get("Docker-Content-Digest")
	if !ValidDigest(d) {
		return "", nil
	}
	return d, nil
}

// fetchManifest GETs ref and stores it. want, when set, is the digest the
// bytes must hash to.
func (s *Server) fetchManifest(ctx context.Context, repo, ref, want string) ([]byte, string, error) {
	s.cfg.Counters.ManifestGets.Add(1)
	resp, err := s.cfg.Upstream.Do(ctx, http.MethodGet, repo, "/v2/"+repo+"/manifests/"+ref, manifestAccept)
	if err != nil {
		return nil, "", err
	}
	defer drain(resp)
	switch {
	case resp.StatusCode == http.StatusNotFound:
		return nil, "", errNotFound
	case resp.StatusCode != http.StatusOK:
		return nil, "", fmt.Errorf("%w: status %d", errUpstream, resp.StatusCode)
	case resp.ContentLength > MaxManifestBytes:
		return nil, "", ErrTooLarge
	}
	mt, ok := ManifestMediaType(resp.Header.Get("Content-Type"))
	if !ok {
		return nil, "", errMediaType
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, MaxManifestBytes+1))
	if err != nil {
		return nil, "", err
	}
	if len(b) > MaxManifestBytes {
		return nil, "", ErrTooLarge
	}
	if resp.ContentLength >= 0 && int64(len(b)) != resp.ContentLength {
		return nil, "", ErrTruncated
	}
	got := digestOf(b)
	if want != "" && got != want {
		return nil, "", ErrDigestMismatch
	}
	if hd := resp.Header.Get("Docker-Content-Digest"); hd != "" && hd != got {
		return nil, "", ErrDigestMismatch
	}
	if err := s.cfg.Store.PutManifest(got, b, mt); err != nil {
		return nil, "", err
	}
	if err := s.cfg.Store.AddManifestRepo(got, repo); err != nil {
		return nil, "", err
	}
	return b, mt, nil
}

// confirm checks that repo may be served the cached content d of kind: the
// repository is in the content's index, or one HEAD upstream says the
// repository holds d, which is then recorded. Without it a digest learnt
// from one repository would open the cached content to any other name.
func (s *Server) confirm(ctx context.Context, kind, repo, d string) error {
	path := "/v2/" + repo + "/blobs/" + d
	has := s.cfg.Store.BlobHasRepo
	add := s.cfg.Store.AddBlobRepo
	var accept []string
	if kind == KindManifest {
		path = "/v2/" + repo + "/manifests/" + d
		has, add, accept = s.cfg.Store.ManifestHasRepo, s.cfg.Store.AddManifestRepo, manifestAccept
	}
	if has(d, repo) {
		return nil
	}
	s.cfg.Counters.Probes.Add(1)
	ok, err := s.cfg.Upstream.Probe(ctx, repo, path, accept)
	if err != nil {
		return fmt.Errorf("%w: %v", errUnavailable, err)
	}
	if !ok {
		return errNotFound
	}
	return add(d, repo)
}

// ManifestMediaType reads a Content-Type header and returns its media type
// when it is one of the OCI or Docker v2 manifest types, the only ones the
// cache stores or serves. Parameters are dropped.
func ManifestMediaType(contentType string) (string, bool) {
	mt, _, err := mime.ParseMediaType(contentType)
	if err != nil || !manifestTypes[mt] {
		return "", false
	}
	return mt, true
}

func digestOf(b []byte) string {
	h := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(h[:])
}

// ---- blobs ----

func (s *Server) serveBlob(w http.ResponseWriter, r *http.Request, repo, d string, st *reqStat) {
	f, fi, err := s.cfg.Store.OpenBlob(d)
	if err == nil {
		st.result = "hit"
	} else {
		st.result = "miss"
		if err := s.fillBlob(r.Context(), repo, d); err != nil {
			s.fail(w, err, st)
			return
		}
		f, fi, err = s.cfg.Store.OpenBlob(d)
		if err != nil {
			s.fail(w, err, st)
			return
		}
	}
	defer func() { _ = f.Close() }()
	// The blob may have been fetched for another repository, by this
	// request's flight or long before.
	ctx, cancel := context.WithTimeout(r.Context(), manifestTimeout)
	err = s.confirm(ctx, KindBlob, repo, d)
	cancel()
	if err != nil {
		if st.result == "hit" {
			st.result = "refused"
		}
		s.fail(w, err, st)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Docker-Content-Digest", d)
	w.Header().Set("Content-Length", strconv.FormatInt(fi.Size(), 10))
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodGet {
		_, _ = io.Copy(w, f)
	}
}

// fillBlob fetches a missing blob once, however many requests wait for it.
// The download runs on its own and goes on while at least one request waits
// for it; when the last one hangs up it is cancelled, so an abandoned pull
// does not go on filling the disk (review of K2, S1). At most
// MaxParallelFills downloads run at once; the others wait for a slot.
func (s *Server) fillBlob(ctx context.Context, repo, d string) error {
	s.mu.Lock()
	f, ok := s.flights[d]
	if !ok {
		// A flight that ended between the caller's miss and this lock has
		// already renamed the blob into place.
		if fi, err := os.Stat(s.cfg.Store.blobPath(d)); err == nil && fi.Mode().IsRegular() {
			s.mu.Unlock()
			return nil
		}
		fctx, cancel := context.WithTimeout(context.Background(), s.cfg.BlobFetchTimeout)
		f = &flight{done: make(chan struct{}), cancel: cancel}
		s.flights[d] = f
		go s.runFlight(fctx, f, repo, d)
	}
	f.waiters++
	s.mu.Unlock()
	select {
	case <-f.done:
		return f.err
	case <-ctx.Done():
		s.mu.Lock()
		f.waiters--
		if f.waiters == 0 {
			f.cancel()
			// A request that comes later starts a new download.
			if s.flights[d] == f {
				delete(s.flights, d)
			}
		}
		s.mu.Unlock()
		return ctx.Err()
	}
}

func (s *Server) runFlight(ctx context.Context, f *flight, repo, d string) {
	var err error
	select {
	case s.slots <- struct{}{}:
		err = s.fetchBlob(ctx, repo, d)
		<-s.slots
	case <-ctx.Done():
		err = ctx.Err()
	}
	f.cancel()
	s.mu.Lock()
	if s.flights[d] == f {
		delete(s.flights, d)
	}
	s.mu.Unlock()
	f.err = err
	close(f.done)
}

// reserve claims room for a blob of n bytes (n < 0: unknown, the blob limit
// is claimed). It refuses when the volume's free space, less what running
// fills already claimed and less n, would fall under MinFreeBytes. The
// returned function gives the room back.
func (s *Server) reserve(n int64) (func(), error) {
	if n < 0 || n > s.cfg.MaxBlobBytes {
		n = s.cfg.MaxBlobBytes
	}
	free, err := s.cfg.FreeBytes(s.cfg.Store.Root())
	if err != nil {
		return nil, fmt.Errorf("%w: %v", errNoSpace, err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if free-s.reserved-n < s.cfg.MinFreeBytes {
		return nil, errNoSpace
	}
	s.reserved += n
	return func() {
		s.mu.Lock()
		s.reserved -= n
		s.mu.Unlock()
	}, nil
}

func (s *Server) fetchBlob(ctx context.Context, repo, d string) error {
	s.cfg.Counters.BlobGets.Add(1)
	resp, err := s.cfg.Upstream.Do(ctx, http.MethodGet, repo, "/v2/"+repo+"/blobs/"+d, nil)
	if err != nil {
		return err
	}
	defer drain(resp)
	switch {
	case resp.StatusCode == http.StatusNotFound:
		return errNotFound
	case resp.StatusCode != http.StatusOK:
		return fmt.Errorf("%w: status %d", errUpstream, resp.StatusCode)
	}
	if resp.ContentLength > s.cfg.MaxBlobBytes {
		return ErrTooLarge
	}
	release, err := s.reserve(resp.ContentLength)
	if err != nil {
		return err
	}
	defer release()
	if err := s.cfg.Store.PutBlob(d, resp.Body, resp.ContentLength, s.cfg.MaxBlobBytes); err != nil {
		return err
	}
	return s.cfg.Store.AddBlobRepo(d, repo)
}

// ---- errors ----

func (s *Server) fail(w http.ResponseWriter, err error, st *reqStat) {
	switch {
	case errors.Is(err, errNotFound), errors.Is(err, fs.ErrNotExist):
		writeErr(w, http.StatusNotFound, "MANIFEST_UNKNOWN", "not found")
	case errors.Is(err, errNoSpace):
		st.result += "/disk"
		s.cfg.Log.Warn("disk", "err", err.Error())
		writeErr(w, http.StatusInsufficientStorage, "UNAVAILABLE", "the Mac disk is too full")
	default:
		st.result += "/error"
		s.cfg.Log.Warn("upstream", "err", err.Error())
		writeErr(w, http.StatusBadGateway, "UNAVAILABLE", "upstream fetch failed")
	}
}

func writeErr(w http.ResponseWriter, code int, ocicode, msg string) {
	var b bytes.Buffer
	_ = json.NewEncoder(&b).Encode(map[string]any{
		"errors": []map[string]string{{"code": ocicode, "message": msg}},
	})
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", strconv.Itoa(b.Len()))
	w.WriteHeader(code)
	_, _ = w.Write(b.Bytes())
}
