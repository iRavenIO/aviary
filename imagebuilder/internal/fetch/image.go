package fetch

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"gitlab.com/koushamad/aviary/imagebuilder/internal/sums"
)

// SignatureVerifier checks the detached OpenPGP signature of SHA256SUMS
// against the key carried in the app. Package verify implements it (M1 plan,
// task 25).
type SignatureVerifier interface {
	// VerifyDetached returns nil only when signature is a valid detached
	// signature of signed.
	VerifyDetached(signed, signature []byte) error
}

// ErrNoVerifier means no signature verifier was given. Without one a download
// is never marked verified, so FetchImage refuses to start.
var ErrNoVerifier = errors.New("no signature verifier: a download is never marked verified without one")

// ErrSignature wraps a refusal of the signature verifier.
var ErrSignature = errors.New("signature of SHA256SUMS is not valid")

// MarkerName is the file that marks a download folder as verified. It is
// written last, only after the signature and the checksum have passed.
//
// Spec is silent on how a verified download is recorded. A marker file
// written last by rename is the plainest form that a crash cannot fake.
const MarkerName = "verified.json"

// Size limits. Spec is silent on them.
const (
	// MaxImageBytes is far above the 588 MB image of 14 November 2026 (spike 1).
	MaxImageBytes int64 = 4 << 30
	// MaxSignatureBytes is far above a detached signature of a few hundred bytes.
	MaxSignatureBytes int64 = 64 << 10
)

// Marker is the content of MarkerName.
type Marker struct {
	BaseURL    string    `json:"baseURL"`
	Release    string    `json:"release"`
	Image      string    `json:"image"`
	ImagePath  string    `json:"imagePath"`
	SHA256     string    `json:"sha256"`
	Bytes      int64     `json:"bytes"`
	VerifiedAt time.Time `json:"verifiedAt"`
	// Cached is true when the image was already verified and nothing was downloaded.
	Cached bool `json:"cached,omitempty"`
}

// FetchImage downloads the OS image of src into dir and checks it.
//
// The order is: SHA256SUMS and its signature; the signature check; the
// image's line in SHA256SUMS; the image, checked against that line; the
// marker. Nothing from SHA256SUMS is parsed before its signature passes.
// When dir already holds a verified download of the same source whose files
// still pass, nothing is downloaded.
func FetchImage(ctx context.Context, c *Client, src Source, dir string, v SignatureVerifier) (Marker, error) {
	if v == nil {
		return Marker{}, ErrNoVerifier
	}
	if err := src.Validate(); err != nil {
		return Marker{}, err
	}
	if !filepath.IsAbs(dir) {
		return Marker{}, fmt.Errorf("download folder %q is not absolute", dir)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return Marker{}, err
	}
	log := c.log()
	markerPath := filepath.Join(dir, MarkerName)
	sumsPath := filepath.Join(dir, SumsName)
	sigPath := filepath.Join(dir, SignatureName)
	imagePath := filepath.Join(dir, src.Image)

	if m, ok := cached(src, dir, v); ok {
		log.Info("fetch.cached", "image", imagePath, "sha256", m.SHA256)
		return m, nil
	}
	if err := os.Remove(markerPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		return Marker{}, err
	}

	log.Info("fetch.start", "folder", src.FolderURL(), "image", src.Image)
	if _, err := c.Download(ctx, src.SumsURL(), sumsPath, Want{MaxBytes: sums.MaxSize}); err != nil {
		return Marker{}, fmt.Errorf("SHA256SUMS: %w", err)
	}
	if _, err := c.Download(ctx, src.SignatureURL(), sigPath, Want{MaxBytes: MaxSignatureBytes}); err != nil {
		return Marker{}, fmt.Errorf("SHA256SUMS.gpg: %w", err)
	}
	signed, err := os.ReadFile(sumsPath)
	if err != nil {
		return Marker{}, err
	}
	sig, err := os.ReadFile(sigPath)
	if err != nil {
		return Marker{}, err
	}
	if err := v.VerifyDetached(signed, sig); err != nil {
		_ = os.Remove(sumsPath)
		_ = os.Remove(sigPath)
		log.Error("fetch.signature", "error", err.Error())
		return Marker{}, fmt.Errorf("%w: %v", ErrSignature, err)
	}
	log.Info("fetch.signature", "result", "valid")

	entries, err := sums.Parse(signed)
	if err != nil {
		return Marker{}, err
	}
	want, err := sums.Find(entries, src.Image)
	if err != nil {
		return Marker{}, err
	}
	res, err := c.Download(ctx, src.ImageURL(), imagePath, Want{SHA256: &want, MaxBytes: MaxImageBytes})
	if err != nil {
		return Marker{}, fmt.Errorf("%s: %w", src.Image, err)
	}
	log.Info("fetch.checksum", "result", "match", "sha256", res.SHA256.String())

	m := Marker{
		BaseURL:    src.BaseURL,
		Release:    src.Release,
		Image:      src.Image,
		ImagePath:  imagePath,
		SHA256:     res.SHA256.String(),
		Bytes:      res.Bytes,
		VerifiedAt: time.Now().UTC(),
	}
	if err := writeMarker(markerPath, m); err != nil {
		return Marker{}, err
	}
	log.Info("fetch.verified", "image", imagePath, "sha256", m.SHA256, "bytes", m.Bytes)
	return m, nil
}

// cached reports a verified download that still passes every check.
func cached(src Source, dir string, v SignatureVerifier) (Marker, bool) {
	data, err := os.ReadFile(filepath.Join(dir, MarkerName))
	if err != nil {
		return Marker{}, false
	}
	var m Marker
	if err := json.Unmarshal(data, &m); err != nil {
		return Marker{}, false
	}
	imagePath := filepath.Join(dir, src.Image)
	if m.BaseURL != src.BaseURL || m.Release != src.Release || m.Image != src.Image || m.ImagePath != imagePath {
		return Marker{}, false
	}
	signed, err := os.ReadFile(filepath.Join(dir, SumsName))
	if err != nil {
		return Marker{}, false
	}
	sig, err := os.ReadFile(filepath.Join(dir, SignatureName))
	if err != nil {
		return Marker{}, false
	}
	if v.VerifyDetached(signed, sig) != nil {
		return Marker{}, false
	}
	entries, err := sums.Parse(signed)
	if err != nil {
		return Marker{}, false
	}
	want, err := sums.Find(entries, src.Image)
	if err != nil || want.String() != m.SHA256 {
		return Marker{}, false
	}
	if _, err := sums.VerifyFile(imagePath, want); err != nil {
		return Marker{}, false
	}
	m.Cached = true
	return m, true
}

func writeMarker(path string, m Marker) error {
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + PartialSuffix
	if err := os.WriteFile(tmp, append(data, '\n'), 0o600); err != nil {
		return err
	}
	f, err := os.Open(tmp)
	if err != nil {
		return err
	}
	syncErr := f.Sync()
	_ = f.Close()
	if syncErr != nil {
		return syncErr
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	return syncDir(filepath.Dir(path))
}
