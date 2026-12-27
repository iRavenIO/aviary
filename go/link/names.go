package link

import (
	"strings"
	"unicode"
)

// GitRefuses says whether git takes no file of this path: one of its parts is .git, or is .git for a file system of
// a Mac or of Windows, and for a link also .gitmodules. The rules are those of verify_path in git's read-cache.c
// with core.protectHFS and core.protectNTFS on.
func GitRefuses(path string, isLink bool) bool {
	// A backslash divides folders on Windows, so what follows one counts too.
	for part := range strings.FieldsFuncSeq(path, func(r rune) bool { return r == '/' || r == '\\' }) {
		if isDotGit(part, "git", "git~1") || isLink && (isDotGit(part, "gitmodules", "") || isShortGitmodules(part)) {
			return true
		}
	}
	return false
}

// isDotGit says whether a part is "."+name, or short, on one of the file systems.
func isDotGit(part, name, short string) bool {
	seen := strings.Map(func(r rune) rune {
		switch {
		case r >= 0x200c && r <= 0x200f, r >= 0x202a && r <= 0x202e, r >= 0x206a && r <= 0x206f, r == 0xfeff:
			return -1 // a Mac's older file system does not see these
		}
		return r
	}, part)
	if asciiFold(seen, "."+name) {
		return true
	}
	plain := windowsName(part)
	return asciiFold(plain, "."+name) || short != "" && asciiFold(plain, short)
}

// windowsName is what Windows makes of a name: without a stream after ":", and without dots and spaces at the end.
func windowsName(part string) string {
	part, _, _ = strings.Cut(part, ":")
	return strings.TrimRight(part, ". ")
}

// isShortGitmodules knows the names with 8 letters that Windows gives to .gitmodules.
func isShortGitmodules(part string) bool {
	name := strings.ToLower(windowsName(part))
	head, number, ok := strings.Cut(name, "~")
	if !ok || len(name) != 8 || number[0] < '1' || strings.Trim(number, "0123456789") != "" {
		return false
	}
	return head == "gitmod" && number <= "4" || strings.HasPrefix("gi7eba", head)
}

// asciiFold compares without the case of ASCII letters only. strings.EqualFold would also take the Kelvin sign for a k.
func asciiFold(a, b string) bool { return len(a) == len(b) && strings.EqualFold(a, b) }

// CaseNames finds paths that are one path where case does not count, as on most Macs. A folder on the way counts too.
type CaseNames map[string]string

// Clash takes path in, and says whether it, or a folder above it, is there already in another case. Such a path is
// not taken in.
func (c CaseNames) Clash(path string) bool {
	folded := strings.Map(foldRune, path)
	for i, f := 0, 0; i <= len(path); i++ {
		if i < len(path) && path[i] != '/' {
			continue
		}
		// The same part ends in both at the same number of slashes.
		n := strings.IndexByte(folded[f:]+"/", '/') + f
		if old, there := c[folded[:n]]; there && old != path[:i] {
			return true
		}
		f = n + 1
	}
	for i, f := 0, 0; i <= len(path); i++ {
		if i < len(path) && path[i] != '/' {
			continue
		}
		n := strings.IndexByte(folded[f:]+"/", '/') + f
		c[folded[:n]] = path[:i]
		f = n + 1
	}
	return false
}

// foldRune gives the same rune for all that differ in case only.
func foldRune(r rune) rune {
	least := r
	for next := unicode.SimpleFold(r); next != r; next = unicode.SimpleFold(next) {
		least = min(least, next)
	}
	return least
}
