// Package fetch downloads the OS image over HTTPS.
//
// Only the standard library is used. Every connection goes through an
// injected dialer, which in the product is the guard of package netcheck.
// A download goes to a temporary file beside its destination, resumes with a
// Range request after a cut, is checked, and only then is renamed into place.
package fetch

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"gitlab.com/koushamad/aviary/imagebuilder/internal/sums"
)

// Errors returned by this package.
var (
	ErrNotHTTPS         = errors.New("address is not HTTPS")
	ErrInsecureRedirect = errors.New("redirect to an address that is not HTTPS")
	ErrTooManyRedirects = errors.New("too many redirects")
	ErrTooLarge         = errors.New("download is larger than the limit")
	ErrChecksum         = errors.New("download does not match its SHA-256")
	ErrStatus           = errors.New("server answered with an error status")
)

// PartialSuffix is added to a destination's name while it downloads.
const PartialSuffix = ".partial"

// maxRedirects is the most redirects one request follows.
const maxRedirects = 10

// DialFunc dials a network connection.
type DialFunc func(ctx context.Context, network, address string) (net.Conn, error)

// NewHTTPClient returns a client that dials only through dial, trusts roots
// (nil means the system roots), uses no proxy, never decompresses, and
// follows redirects only to HTTPS addresses.
func NewHTTPClient(dial DialFunc, roots *x509.CertPool) *http.Client {
	tr := &http.Transport{
		// The system proxy is never used (amendment A7): behind a proxy the
		// guard would not see the real destination.
		Proxy:       nil,
		DialContext: dial,
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
			RootCAs:    roots,
		},
		// A transparent gzip decode would break Range resumes and the byte count.
		DisableCompression:    true,
		TLSHandshakeTimeout:   30 * time.Second,
		ResponseHeaderTimeout: 60 * time.Second,
		IdleConnTimeout:       90 * time.Second,
		MaxIdleConns:          2,
	}
	return &http.Client{
		Transport:     tr,
		CheckRedirect: checkRedirect,
	}
}

func checkRedirect(req *http.Request, via []*http.Request) error {
	if req.URL.Scheme != "https" {
		return fmt.Errorf("%w: %s", ErrInsecureRedirect, req.URL.Redacted())
	}
	if len(via) >= maxRedirects {
		return ErrTooManyRedirects
	}
	return nil
}

// Client downloads files.
type Client struct {
	HTTP *http.Client
	// Log receives JSON-friendly events. Nil discards them.
	Log *slog.Logger
	// Attempts is how many requests one download may make. Zero means 5.
	Attempts int
	// RetryDelay is the pause before a new attempt. Zero means none.
	RetryDelay time.Duration
	// ProgressEvery is the number of bytes between progress events. Zero means 64 MiB.
	ProgressEvery int64
}

// Want says what a download must be.
type Want struct {
	// SHA256 is the expected digest. Nil means the digest is computed but not compared.
	SHA256 *sums.Digest
	// MaxBytes is the largest size accepted. It must be positive.
	MaxBytes int64
}

// Result describes a finished download.
type Result struct {
	Path     string
	Bytes    int64
	SHA256   sums.Digest
	Attempts int
	// Resumed is true when at least one request continued a partial file.
	Resumed bool
}

func (c *Client) log() *slog.Logger {
	if c.Log == nil {
		return slog.New(slog.DiscardHandler)
	}
	return c.Log
}

// Download fetches rawURL into dest.
//
// The body is written to dest plus PartialSuffix. A partial file left by an
// earlier call is resumed. After a cut the download resumes with a Range
// request, up to the attempt limit. When the body is complete the file is
// hashed; on a mismatch with want.SHA256 the partial file is removed and
// ErrChecksum is returned. Only a file that passes is renamed to dest.
// A cancelled context keeps the partial file for a later resume.
func (c *Client) Download(ctx context.Context, rawURL, dest string, want Want) (Result, error) {
	res := Result{Path: dest}
	u, err := url.Parse(rawURL)
	if err != nil {
		return res, fmt.Errorf("address: %w", err)
	}
	if u.Scheme != "https" || u.Host == "" {
		return res, fmt.Errorf("%w: %s", ErrNotHTTPS, u.Redacted())
	}
	if want.MaxBytes <= 0 {
		return res, errors.New("download has no size limit")
	}
	attempts := c.Attempts
	if attempts <= 0 {
		attempts = 5
	}
	partial := dest + PartialSuffix
	f, err := os.OpenFile(partial, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return res, err
	}
	closed := false
	defer func() {
		if !closed {
			_ = f.Close()
		}
	}()

	var validator string
	var lastErr error
	done := false
	for res.Attempts < attempts && !done {
		if res.Attempts > 0 && c.RetryDelay > 0 {
			select {
			case <-ctx.Done():
				return res, ctx.Err()
			case <-time.After(c.RetryDelay):
			}
		}
		res.Attempts++
		var resumed bool
		done, resumed, validator, lastErr = c.attempt(ctx, u.String(), f, want.MaxBytes, validator)
		if resumed {
			res.Resumed = true
		}
		if lastErr == nil {
			continue
		}
		if ctx.Err() != nil {
			return res, ctx.Err()
		}
		var fatal fatalError
		if errors.As(lastErr, &fatal) {
			if errors.Is(lastErr, ErrTooLarge) {
				_ = f.Close()
				closed = true
				_ = os.Remove(partial)
			}
			return res, fatal.err
		}
		c.log().Warn("download.retry", "url", u.Redacted(), "attempt", res.Attempts, "error", lastErr.Error())
	}
	if !done {
		return res, fmt.Errorf("download of %s did not finish after %d attempts: %w", u.Redacted(), res.Attempts, lastErr)
	}

	if err := f.Sync(); err != nil {
		return res, err
	}
	if err := f.Close(); err != nil {
		closed = true
		return res, err
	}
	closed = true

	got, n, err := sums.HashFile(partial)
	if err != nil {
		return res, err
	}
	res.Bytes = n
	res.SHA256 = got
	if want.SHA256 != nil && got != *want.SHA256 {
		_ = os.Remove(partial)
		c.log().Error("download.checksum", "url", u.Redacted(), "got", got.String(), "want", want.SHA256.String())
		return res, fmt.Errorf("%w: %s has %s, want %s", ErrChecksum, filepath.Base(dest), got, want.SHA256)
	}
	if err := os.Rename(partial, dest); err != nil {
		return res, err
	}
	if err := syncDir(filepath.Dir(dest)); err != nil {
		return res, err
	}
	c.log().Info("download.done", "url", u.Redacted(), "bytes", n, "sha256", got.String(), "attempts", res.Attempts, "resumed", res.Resumed)
	return res, nil
}

// fatalError marks an error that a new attempt cannot fix.
type fatalError struct{ err error }

func (e fatalError) Error() string { return e.err.Error() }
func (e fatalError) Unwrap() error { return e.err }

// attempt makes one request and appends its body to f. It returns whether
// the body is complete, whether this request resumed, the validator to send
// in If-Range next time, and an error.
func (c *Client) attempt(ctx context.Context, rawURL string, f *os.File, maxBytes int64, validator string) (bool, bool, string, error) {
	offset, err := f.Seek(0, io.SeekEnd)
	if err != nil {
		return false, false, validator, fatalError{err}
	}
	if offset > maxBytes {
		if err := truncate(f); err != nil {
			return false, false, validator, fatalError{err}
		}
		offset = 0
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return false, false, validator, fatalError{err}
	}
	req.Header.Set("Accept-Encoding", "identity")
	if offset > 0 {
		req.Header.Set("Range", "bytes="+strconv.FormatInt(offset, 10)+"-")
		// Spec is silent on how a resume knows the file did not change. Within
		// one call the validator of the first answer goes in If-Range. Across
		// calls nothing is kept; a mixed file fails the SHA-256 check and is removed.
		if validator != "" {
			req.Header.Set("If-Range", validator)
		}
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		if errors.Is(err, ErrInsecureRedirect) || errors.Is(err, ErrTooManyRedirects) {
			return false, false, validator, fatalError{err}
		}
		return false, false, validator, err
	}
	defer func() { _ = resp.Body.Close() }()

	if v := resp.Header.Get("ETag"); v != "" && !strings.HasPrefix(v, "W/") {
		validator = v
	} else if v := resp.Header.Get("Last-Modified"); v != "" {
		validator = v
	}

	resumed := false
	switch resp.StatusCode {
	case http.StatusOK:
		if offset > 0 {
			c.log().Info("download.restart", "url", req.URL.Redacted(), "reason", "server sent the whole file")
		}
		if err := truncate(f); err != nil {
			return false, false, validator, fatalError{err}
		}
		offset = 0
	case http.StatusPartialContent:
		start, _, err := parseContentRange(resp.Header.Get("Content-Range"))
		if err != nil || start != offset {
			// The server sent another part than asked for; start again.
			if err := truncate(f); err != nil {
				return false, false, validator, fatalError{err}
			}
			return false, false, "", fmt.Errorf("unexpected content range %q for offset %d", resp.Header.Get("Content-Range"), offset)
		}
		resumed = true
		c.log().Info("download.resume", "url", req.URL.Redacted(), "offset", offset)
	case http.StatusRequestedRangeNotSatisfiable:
		if total, ok := parseUnsatisfiedRange(resp.Header.Get("Content-Range")); ok && total == offset {
			// The partial file is already complete.
			return true, false, validator, nil
		}
		if err := truncate(f); err != nil {
			return false, false, validator, fatalError{err}
		}
		return false, false, "", errors.New("range not satisfiable; starting again")
	default:
		err := fmt.Errorf("%w: %s for %s", ErrStatus, resp.Status, req.URL.Redacted())
		if resp.StatusCode >= 500 || resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == http.StatusRequestTimeout {
			return false, false, validator, err
		}
		return false, false, validator, fatalError{err}
	}

	if resp.ContentLength >= 0 && offset+resp.ContentLength > maxBytes {
		return false, resumed, validator, fatalError{fmt.Errorf("%w: %d bytes, limit %d", ErrTooLarge, offset+resp.ContentLength, maxBytes)}
	}
	w := &progressWriter{f: f, log: c.log(), url: req.URL.Redacted(), every: c.progressEvery(), written: offset, next: offset + c.progressEvery()}
	limit := maxBytes - offset
	n, err := io.Copy(w, io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return false, resumed, validator, err
	}
	if n > limit {
		return false, resumed, validator, fatalError{fmt.Errorf("%w: more than %d bytes", ErrTooLarge, maxBytes)}
	}
	if resp.ContentLength >= 0 && n != resp.ContentLength {
		return false, resumed, validator, fmt.Errorf("body ended after %d of %d bytes", n, resp.ContentLength)
	}
	return true, resumed, validator, nil
}

func (c *Client) progressEvery() int64 {
	if c.ProgressEvery > 0 {
		return c.ProgressEvery
	}
	return 64 << 20
}

type progressWriter struct {
	f       *os.File
	log     *slog.Logger
	url     string
	every   int64
	written int64
	next    int64
}

func (p *progressWriter) Write(b []byte) (int, error) {
	n, err := p.f.Write(b)
	p.written += int64(n)
	if p.written >= p.next {
		p.log.Info("download.progress", "url", p.url, "bytes", p.written)
		p.next = p.written + p.every
	}
	return n, err
}

func truncate(f *os.File) error {
	if err := f.Truncate(0); err != nil {
		return err
	}
	_, err := f.Seek(0, io.SeekStart)
	return err
}

// parseContentRange reads "bytes start-end/total" and returns start and end.
func parseContentRange(v string) (int64, int64, error) {
	rest, ok := strings.CutPrefix(v, "bytes ")
	if !ok {
		return 0, 0, fmt.Errorf("content range %q has no bytes unit", v)
	}
	span, _, ok := strings.Cut(rest, "/")
	if !ok {
		return 0, 0, fmt.Errorf("content range %q has no total", v)
	}
	a, b, ok := strings.Cut(span, "-")
	if !ok {
		return 0, 0, fmt.Errorf("content range %q has no span", v)
	}
	start, err := strconv.ParseInt(a, 10, 64)
	if err != nil || start < 0 {
		return 0, 0, fmt.Errorf("content range %q has a bad start", v)
	}
	end, err := strconv.ParseInt(b, 10, 64)
	if err != nil || end < start {
		return 0, 0, fmt.Errorf("content range %q has a bad end", v)
	}
	return start, end, nil
}

// parseUnsatisfiedRange reads "bytes */total".
func parseUnsatisfiedRange(v string) (int64, bool) {
	rest, ok := strings.CutPrefix(v, "bytes */")
	if !ok {
		return 0, false
	}
	total, err := strconv.ParseInt(rest, 10, 64)
	if err != nil || total < 0 {
		return 0, false
	}
	return total, true
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer func() { _ = d.Close() }()
	return d.Sync()
}
