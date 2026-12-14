// Package regcache is the pull-through registry cache of task K2 (spike SK-2).
// It serves the read side of the OCI distribution API from a folder on the
// Mac and fetches a missing manifest or blob from Docker Hub.
//
// Everything that comes from a request or from the registry is hostile: a
// name, tag or digest is checked against its grammar before any path is
// built from it, and every blob and manifest is stored only after its SHA-256
// matched the digest.
package regcache

import (
	"errors"
	"regexp"
	"strings"
)

// MaxNameLength bounds a repository name (OCI distribution spec: 255 with
// the host name; Spec is silent for a mirror, so the whole name is capped).
const MaxNameLength = 255

var (
	// nameRe is the OCI distribution path grammar. A component starts and ends
	// with [a-z0-9]; the only separators are ".", "_", "__" and "-" runs, so
	// "..", "." and "" can never be a component.
	nameRe = regexp.MustCompile(`^[a-z0-9]+(?:(?:\.|_|__|-+)[a-z0-9]+)*(?:/[a-z0-9]+(?:(?:\.|_|__|-+)[a-z0-9]+)*)*$`)
	tagRe  = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$`)
	// digestRe accepts only sha256, the one algorithm the cache verifies.
	digestRe = regexp.MustCompile(`^sha256:[a-f0-9]{64}$`)
)

// Errors of the grammar checks.
var (
	ErrName   = errors.New("invalid repository name")
	ErrTag    = errors.New("invalid tag")
	ErrDigest = errors.New("invalid digest")
)

// NormalizeName checks a repository name and adds the Docker Hub "library/"
// prefix to a one-component name.
func NormalizeName(name string) (string, error) {
	if len(name) == 0 || len(name) > MaxNameLength || !nameRe.MatchString(name) {
		return "", ErrName
	}
	if !strings.Contains(name, "/") {
		name = "library/" + name
		if len(name) > MaxNameLength {
			return "", ErrName
		}
	}
	return name, nil
}

// ValidTag reports whether s is a tag by the OCI grammar.
func ValidTag(s string) bool { return tagRe.MatchString(s) }

// ValidDigest reports whether s is "sha256:" and 64 lowercase hex digits.
func ValidDigest(s string) bool { return digestRe.MatchString(s) }

// digestHex returns the hex part of a digest that ValidDigest accepted.
func digestHex(d string) string { return strings.TrimPrefix(d, "sha256:") }
