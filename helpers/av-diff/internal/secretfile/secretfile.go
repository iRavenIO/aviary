// Package secretfile decides whether a package manager file holds an auth
// token (ruling H13, open point 10). Such a file is excluded like the other
// secret files.
package secretfile

import (
	"bytes"
	"strings"
)

// names are the files checked. The match is on the base name and ignores
// case, because a case-insensitive volume serves `.NPMRC` as `.npmrc`.
var names = []string{".npmrc", ".pypirc", ".yarnrc.yml"}

// keys are the auth keys of H13. The match ignores case: a false positive only
// excludes a file, a false negative would let a token through.
var keys = []string{"_authToken", "_auth", "_password", "password", "npmAuthToken", "npmAuthIdent"}

// HoldsToken reports whether the file with base name `.npmrc`, `.pypirc` or
// `.yarnrc.yml` (name may be a slash-separated path) holds a line whose key is
// one of the auth keys. It is false for every other name.
//
// A key is the text before the first `=` or the first `:` on the line, with
// spaces and quotes taken off. For a scoped npm key such as
// `//registry.npmjs.org/:_authToken`, the part after the last `:` counts.
func HoldsToken(name string, content []byte) bool {
	base := name
	if i := strings.LastIndexByte(base, '/'); i >= 0 {
		base = base[i+1:]
	}
	known := false
	for _, n := range names {
		if strings.EqualFold(base, n) {
			known = true
		}
	}
	if !known {
		return false
	}
	content = bytes.TrimPrefix(content, []byte("\xEF\xBB\xBF"))
	for len(content) > 0 {
		line := content
		if i := bytes.IndexByte(content, '\n'); i >= 0 {
			line, content = content[:i], content[i+1:]
		} else {
			content = nil
		}
		if lineHoldsKey(string(line)) {
			return true
		}
	}
	return false
}

func lineHoldsKey(line string) bool {
	line = strings.TrimSpace(line)
	if line == "" || line[0] == '#' || line[0] == ';' {
		return false
	}
	// A YAML list item may carry a mapping: "- npmAuthToken: x".
	line = strings.TrimSpace(strings.TrimPrefix(line, "- "))
	if i := strings.IndexByte(line, '='); i >= 0 {
		key := line[:i]
		if j := strings.LastIndexByte(key, ':'); j >= 0 {
			key = key[j+1:]
		}
		if isKey(key) {
			return true
		}
	}
	if i := strings.IndexByte(line, ':'); i >= 0 && isKey(line[:i]) {
		return true
	}
	return false
}

func isKey(k string) bool {
	k = strings.Trim(strings.TrimSpace(k), `"'`)
	for _, want := range keys {
		if strings.EqualFold(k, want) {
			return true
		}
	}
	return false
}
