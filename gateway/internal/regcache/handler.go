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
	MaxManifestBytes        = 4 << 20
	DefaultMaxBlobBytes     = 10 << 30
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
	errNotFound     = errors.New("not found upstream")
	errUpstream     = errors.New("upstream error")
	errMediaType    = errors.New("manifest media type not allowed")
	errUnavailable  = errors.New("upstream unreachable and nothing cached")
)

// Config of a Server.
type Config struct {
	Store            *Store
	Upstream         *Upstream
	Counters         *Counters
	MaxBlobBytes     int64 // 0: DefaultMaxBlobBytes
	BlobFetchTimeout time.Duration
	Log              *slog.Logger
}

// Server is the HTTP handler of the cache.
type Server struct {
	cfg Config

	mu      sync.Mutex
	flights map[string]*flight
}

type flight struct {
	done chan struct{}
	err  error
}

// NewServer returns the handler.
func NewServer(cfg Config) *Server {
	if cfg.MaxBlobBytes <= 0 {
		cfg.MaxBlobBytes = DefaultMaxBlobBytes
	}
	if cfg.BlobFetchTimeout <= 0 {
		cfg.BlobFetchTimeout = DefaultBlobFetchTimeout
	}
	if cfg.Log == nil {
		cfg.Log = slog.New(slog.NewJSONHandler(io.Discard, nil))
	}
	return &Server{cfg: cfg, flights: map[string]*flight{}}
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
	switch {
	case p == "/v2/" || p == "/v2":
		w.Header().Set("Docker-Distribution-API-Version", "registry/2.0")
		w.WriteHeader(http.StatusOK)
		return
	case p == "/_aviary/stats":
		s.stats(w, r)
		return
	case !strings.HasPrefix(p, "/v2/"):
		writeErr(w, http.StatusNotFound, "NOT_FOUND", "not found")
		return
	}
	rest := p[len("/v2/"):]
	mi := strings.LastIndex(rest, "/manifests/")
	bi := strings.LastIndex(rest, "/blobs/")
	var name, ref, kind string
	switch {
	case mi >= 0 && mi > bi:
		name, ref, kind = rest[:mi], rest[mi+len("/manifests/"):], "manifest"
	case bi >= 0:
		name, ref, kind = rest[:bi], rest[bi+len("/blobs/"):], "blob"
	default:
		writeErr(w, http.StatusNotFound, "NOT_FOUND", "not found")
		return
	}
	repo, err := NormalizeName(name)
	if err != nil {
		st.result = "refused"
		writeErr(w, http.StatusBadRequest, "NAME_INVALID", "invalid repository name")
		return
	}
	if kind == "blob" {
		if !ValidDigest(ref) {
			st.result = "refused"
			writeErr(w, http.StatusBadRequest, "DIGEST_INVALID", "invalid digest")
			return
		}
		s.serveBlob(w, r, repo, ref, st)
		return
	}
	if !ValidDigest(ref) && !ValidTag(ref) {
		st.result = "refused"
		writeErr(w, http.StatusBadRequest, "MANIFEST_INVALID", "invalid reference")
		return
	}
	s.serveManifest(w, r, repo, ref, st)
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
	mt, _, err := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if err != nil || !manifestTypes[mt] {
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
	return b, mt, nil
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
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Docker-Content-Digest", d)
	w.Header().Set("Content-Length", strconv.FormatInt(fi.Size(), 10))
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodGet {
		_, _ = io.Copy(w, f)
	}
}

// fillBlob fetches a missing blob once, however many requests wait for it.
// The download is detached from the first client, so its hang-up does not
// fail the others.
func (s *Server) fillBlob(ctx context.Context, repo, d string) error {
	s.mu.Lock()
	if f, ok := s.flights[d]; ok {
		s.mu.Unlock()
		select {
		case <-f.done:
			return f.err
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	// A flight that ended between the caller's miss and this lock has
	// already renamed the blob into place.
	if fi, err := os.Stat(s.cfg.Store.blobPath(d)); err == nil && fi.Mode().IsRegular() {
		s.mu.Unlock()
		return nil
	}
	f := &flight{done: make(chan struct{})}
	s.flights[d] = f
	s.mu.Unlock()

	fctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), s.cfg.BlobFetchTimeout)
	f.err = s.fetchBlob(fctx, repo, d)
	cancel()

	s.mu.Lock()
	delete(s.flights, d)
	s.mu.Unlock()
	close(f.done)
	return f.err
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
	return s.cfg.Store.PutBlob(d, resp.Body, resp.ContentLength, s.cfg.MaxBlobBytes)
}

// ---- errors ----

func (s *Server) fail(w http.ResponseWriter, err error, st *reqStat) {
	switch {
	case errors.Is(err, errNotFound), errors.Is(err, fs.ErrNotExist):
		writeErr(w, http.StatusNotFound, "MANIFEST_UNKNOWN", "not found")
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
