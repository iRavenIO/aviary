package regcache

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Layout under the root (each path part from a request is checked first):
//
//	blobs/sha256/<hex>                   blob bytes
//	blobs/sha256/<hex>.repos             repositories that hold the blob
//	manifests/sha256/<hex>               manifest bytes
//	manifests/sha256/<hex>.type          its media type
//	manifests/sha256/<hex>.repos         repositories that hold the manifest
//	tags/<repo>/_tags/<tag>              "sha256:<hex>" of the tag's manifest
//	tmp/                                 partial downloads, same file system
//
// "_tags" cannot be a repository component (a component starts with
// [a-z0-9]), so a repository folder and a tag file never collide. The file
// mtime is the last-used time. A ".repos" file lists, one per line, the
// repositories the content was fetched for or that upstream confirmed hold it
// (task K2): content is served for a repository only when it is listed, so a
// digest learnt from one repository never opens another one's content.

// ErrDigestMismatch is returned when content does not hash to its digest.
var (
	ErrDigestMismatch = errors.New("digest mismatch")
	ErrTooLarge       = errors.New("content over the size limit")
	ErrTruncated      = errors.New("content shorter than announced")
)

// MaxReposPerEntry bounds a ".repos" file. Spec is silent: past the bound a
// further repository is not recorded, so it is checked upstream on each use.
const MaxReposPerEntry = 256

// maxReposFileBytes bounds what is read of a ".repos" file.
const maxReposFileBytes = MaxReposPerEntry * (MaxNameLength + 1)

// Store is the folder of the cache.
type Store struct {
	root string
	// reposMu orders the read-modify-write of the ".repos" files.
	reposMu sync.Mutex
}

// OpenStore makes the folders under root (mode 0700) and removes stale
// partial downloads.
func OpenStore(root string) (*Store, error) {
	abs, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	for _, d := range []string{"blobs/sha256", "manifests/sha256", "tags", "tmp"} {
		if err := os.MkdirAll(filepath.Join(abs, d), 0o700); err != nil {
			return nil, err
		}
	}
	tmps, _ := filepath.Glob(filepath.Join(abs, "tmp", "*"))
	for _, t := range tmps {
		_ = os.Remove(t)
	}
	return &Store{root: abs}, nil
}

// Root is the absolute cache folder.
func (s *Store) Root() string { return s.root }

func (s *Store) blobPath(d string) string {
	return filepath.Join(s.root, "blobs", "sha256", digestHex(d))
}

func (s *Store) manifestPath(d string) string {
	return filepath.Join(s.root, "manifests", "sha256", digestHex(d))
}

func (s *Store) tagPath(repo, tag string) string {
	return filepath.Join(s.root, "tags", filepath.FromSlash(repo), "_tags", tag)
}

func touch(p string) {
	now := time.Now()
	_ = os.Chtimes(p, now, now)
}

// OpenBlob opens a cached blob and marks it used. d must be valid.
func (s *Store) OpenBlob(d string) (*os.File, os.FileInfo, error) {
	return openUsed(s.blobPath(d))
}

func openUsed(p string) (*os.File, os.FileInfo, error) {
	f, err := os.Open(p)
	if err != nil {
		return nil, nil, err
	}
	fi, err := f.Stat()
	if err != nil || !fi.Mode().IsRegular() {
		_ = f.Close()
		return nil, nil, fmt.Errorf("not a regular file: %s", p)
	}
	touch(p)
	return f, fi, nil
}

// PutBlob streams r into the cache as digest d. The bytes go to a temporary
// file and are hashed on the way; only a full match is renamed into place.
// want is the announced length or -1.
func (s *Store) PutBlob(d string, r io.Reader, want, limit int64) error {
	return s.put(s.blobPath(d), d, r, want, limit)
}

func (s *Store) put(final, d string, r io.Reader, want, limit int64) error {
	if want > limit {
		return ErrTooLarge
	}
	tmp, err := os.CreateTemp(filepath.Join(s.root, "tmp"), "part-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	ok := false
	defer func() {
		if !ok {
			_ = tmp.Close()
			_ = os.Remove(name)
		}
	}()
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(tmp, h), io.LimitReader(r, limit+1))
	if err != nil {
		return err
	}
	if n > limit {
		return ErrTooLarge
	}
	if want >= 0 && n != want {
		return ErrTruncated
	}
	if "sha256:"+hex.EncodeToString(h.Sum(nil)) != d {
		return ErrDigestMismatch
	}
	if err := tmp.Sync(); err != nil {
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(name, final); err != nil {
		return err
	}
	ok = true
	return nil
}

// ReadManifest returns a cached manifest and its media type. The bytes are
// hashed again and the type checked again before they are returned, so a
// file changed on disk is never served (a manifest is at most 4 MiB).
func (s *Store) ReadManifest(d string) ([]byte, string, error) {
	p := s.manifestPath(d)
	mt, err := readSmall(p+".type", 256)
	if err != nil {
		return nil, "", err
	}
	if !manifestTypes[string(mt)] {
		return nil, "", errMediaType
	}
	f, _, err := openUsed(p)
	if err != nil {
		return nil, "", err
	}
	defer func() { _ = f.Close() }()
	b, err := io.ReadAll(io.LimitReader(f, MaxManifestBytes+1))
	if err != nil {
		return nil, "", err
	}
	if len(b) > MaxManifestBytes {
		return nil, "", ErrTooLarge
	}
	if digestOf(b) != d {
		return nil, "", ErrDigestMismatch
	}
	return b, string(mt), nil
}

// readSmall reads a regular file of at most limit bytes.
func readSmall(p string, limit int64) ([]byte, error) {
	f, err := os.Open(p)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("not a regular file: %s", p)
	}
	b, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(b)) > limit {
		return nil, ErrTooLarge
	}
	return b, nil
}

// BlobHasRepo reports whether repo is recorded for the cached blob d.
func (s *Store) BlobHasRepo(d, repo string) bool { return s.hasRepo(s.blobPath(d), repo) }

// AddBlobRepo records repo for the cached blob d.
func (s *Store) AddBlobRepo(d, repo string) error { return s.addRepo(s.blobPath(d), repo) }

// ManifestHasRepo reports whether repo is recorded for the cached manifest d.
func (s *Store) ManifestHasRepo(d, repo string) bool { return s.hasRepo(s.manifestPath(d), repo) }

// AddManifestRepo records repo for the cached manifest d.
func (s *Store) AddManifestRepo(d, repo string) error { return s.addRepo(s.manifestPath(d), repo) }

// readRepos returns the valid repository names of the index of content p. A
// line that is not a normalized name is dropped.
func readRepos(p string) []string {
	b, err := readSmall(p+".repos", maxReposFileBytes)
	if err != nil {
		return nil
	}
	var out []string
	for _, line := range strings.Split(string(b), "\n") {
		if n, err := NormalizeName(line); err == nil && n == line && len(out) < MaxReposPerEntry {
			out = append(out, line)
		}
	}
	return out
}

func (s *Store) hasRepo(p, repo string) bool {
	s.reposMu.Lock()
	defer s.reposMu.Unlock()
	for _, r := range readRepos(p) {
		if r == repo {
			return true
		}
	}
	return false
}

func (s *Store) addRepo(p, repo string) error {
	if n, err := NormalizeName(repo); err != nil || n != repo {
		return ErrName
	}
	s.reposMu.Lock()
	defer s.reposMu.Unlock()
	have := readRepos(p)
	for _, r := range have {
		if r == repo {
			return nil
		}
	}
	if len(have) >= MaxReposPerEntry {
		return nil
	}
	have = append(have, repo)
	return writeAtomic(s.root, p+".repos", []byte(strings.Join(have, "\n")+"\n"))
}

// PutManifest stores verified manifest bytes under d. The media type file is
// written first, so a manifest file never exists without its type.
func (s *Store) PutManifest(d string, b []byte, mediaType string) error {
	p := s.manifestPath(d)
	if err := writeAtomic(s.root, p+".type", []byte(mediaType)); err != nil {
		return err
	}
	return s.put(p, d, strings.NewReader(string(b)), int64(len(b)), MaxManifestBytes)
}

// TagDigest returns the digest a tag pointed to when last seen.
func (s *Store) TagDigest(repo, tag string) (string, bool) {
	p := s.tagPath(repo, tag)
	b, err := os.ReadFile(p)
	if err != nil {
		return "", false
	}
	d := strings.TrimSpace(string(b))
	if !ValidDigest(d) {
		return "", false
	}
	touch(p)
	return d, true
}

// SetTag records that tag of repo points to d.
func (s *Store) SetTag(repo, tag, d string) error {
	p := s.tagPath(repo, tag)
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	return writeAtomic(s.root, p, []byte(d+"\n"))
}

func writeAtomic(root, final string, b []byte) error {
	tmp, err := os.CreateTemp(filepath.Join(root, "tmp"), "meta-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	if _, err := tmp.Write(b); err != nil {
		_ = tmp.Close()
		_ = os.Remove(name)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(name)
		return err
	}
	if err := os.Rename(name, final); err != nil {
		_ = os.Remove(name)
		return err
	}
	return nil
}
