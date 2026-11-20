// Package sums reads a SHA256SUMS file and checks files against it.
//
// A line is 64 hexadecimal digits, one space, a mode character (a space for
// text mode or '*' for binary mode) and the file name, as sha256sum writes it.
// The parser is strict: any other line is an error.
package sums

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"unicode"
	"unicode/utf8"
)

// MaxSize is the largest SHA256SUMS file that Parse reads.
//
// Spec is silent: a release folder lists a few dozen files, so 1 MiB is far
// above any real file and keeps a hostile server from filling memory.
const MaxSize = 1 << 20

// Digest is a SHA-256 value.
type Digest [sha256.Size]byte

// String returns the digest in lowercase hexadecimal.
func (d Digest) String() string { return hex.EncodeToString(d[:]) }

// ParseDigest reads 64 hexadecimal digits.
func ParseDigest(s string) (Digest, error) {
	var d Digest
	if len(s) != 2*sha256.Size {
		return d, fmt.Errorf("digest has %d characters, want %d", len(s), 2*sha256.Size)
	}
	if _, err := hex.Decode(d[:], []byte(s)); err != nil {
		return d, fmt.Errorf("digest is not hexadecimal: %w", err)
	}
	return d, nil
}

// Entry is one line of a SHA256SUMS file.
type Entry struct {
	Digest Digest
	Name   string
	Binary bool
}

// Errors returned by this package.
var (
	ErrTooLarge = errors.New("SHA256SUMS is larger than the limit")
	ErrNotFound = errors.New("file is not listed in SHA256SUMS")
	ErrMismatch = errors.New("SHA-256 does not match")
)

// Parse reads a whole SHA256SUMS file. Empty lines are skipped. A name that
// appears twice is an error.
func Parse(data []byte) ([]Entry, error) {
	if len(data) > MaxSize {
		return nil, ErrTooLarge
	}
	var out []Entry
	seen := map[string]bool{}
	lineNo := 0
	for len(data) > 0 {
		lineNo++
		var line []byte
		if i := bytes.IndexByte(data, '\n'); i >= 0 {
			line, data = data[:i], data[i+1:]
		} else {
			line, data = data, nil
		}
		if len(line) == 0 {
			continue
		}
		e, err := parseLine(line)
		if err != nil {
			return nil, fmt.Errorf("SHA256SUMS line %d: %w", lineNo, err)
		}
		if seen[e.Name] {
			return nil, fmt.Errorf("SHA256SUMS line %d: %q is listed twice", lineNo, e.Name)
		}
		seen[e.Name] = true
		out = append(out, e)
	}
	return out, nil
}

// ParseReader reads at most MaxSize bytes from r and parses them.
func ParseReader(r io.Reader) ([]Entry, error) {
	data, err := io.ReadAll(io.LimitReader(r, MaxSize+1))
	if err != nil {
		return nil, err
	}
	return Parse(data)
}

func parseLine(line []byte) (Entry, error) {
	var e Entry
	const hexLen = 2 * sha256.Size
	if len(line) < hexLen+3 {
		return e, errors.New("line is too short")
	}
	d, err := ParseDigest(string(line[:hexLen]))
	if err != nil {
		return e, err
	}
	if line[hexLen] != ' ' {
		return e, errors.New("no space after the digest")
	}
	switch line[hexLen+1] {
	case ' ':
	case '*':
		e.Binary = true
	default:
		return e, errors.New("mode is neither ' ' nor '*'")
	}
	name := string(line[hexLen+2:])
	if err := checkName(name); err != nil {
		return e, err
	}
	e.Digest = d
	e.Name = name
	return e, nil
}

func checkName(name string) error {
	if name == "" {
		return errors.New("file name is empty")
	}
	if !utf8.ValidString(name) {
		return errors.New("file name is not UTF-8")
	}
	for _, r := range name {
		if unicode.IsControl(r) {
			return errors.New("file name holds a control character")
		}
	}
	return nil
}

// Format writes entries in the form Parse reads.
func Format(entries []Entry) []byte {
	var b bytes.Buffer
	for _, e := range entries {
		b.WriteString(e.Digest.String())
		if e.Binary {
			b.WriteString(" *")
		} else {
			b.WriteString("  ")
		}
		b.WriteString(e.Name)
		b.WriteByte('\n')
	}
	return b.Bytes()
}

// Find returns the digest listed for name.
func Find(entries []Entry, name string) (Digest, error) {
	for _, e := range entries {
		if e.Name == name {
			return e.Digest, nil
		}
	}
	return Digest{}, fmt.Errorf("%w: %q", ErrNotFound, name)
}

// HashReader streams r through SHA-256 and returns the digest and the byte count.
func HashReader(r io.Reader) (Digest, int64, error) {
	h := sha256.New()
	n, err := io.Copy(h, r)
	if err != nil {
		return Digest{}, n, err
	}
	var d Digest
	copy(d[:], h.Sum(nil))
	return d, n, nil
}

// HashFile streams the file at path through SHA-256.
func HashFile(path string) (Digest, int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return Digest{}, 0, err
	}
	defer func() { _ = f.Close() }()
	return HashReader(f)
}

// VerifyFile returns an error wrapping ErrMismatch when the file's SHA-256
// is not want.
func VerifyFile(path string, want Digest) (int64, error) {
	got, n, err := HashFile(path)
	if err != nil {
		return n, err
	}
	if got != want {
		return n, fmt.Errorf("%w: %s has %s, want %s", ErrMismatch, path, got, want)
	}
	return n, nil
}
