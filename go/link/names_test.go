package link

import "testing"

func TestNamesThatGitRefuses(t *testing.T) {
	for _, p := range []string{
		".git", "a/.git", ".git/a", "a/.GIT/b", "git~1", "a/GIT~1", ".git ", ".git. .", ".git:x", ".git::$INDEX_ALLOCATION/a",
		"git~1:x", ".g\u200cit", "\ufeff.git", ".git\u202e/x", `a\.git`, `a\git~1\b`, `.git\x`,
	} {
		if !GitRefuses(p, false) {
			t.Errorf("%q is let through", p)
		}
	}
	for _, p := range []string{
		".gitmodules", "a/.GitModules", ".gitmodules ", ".gitmodules:x", ".git\u200cmodules", "gitmod~1", "GITMOD~4", "gi7eba~1",
		"gi7eb~10", "gi~12345", "~1234567",
	} {
		if !GitRefuses(p, true) || GitRefuses(p, false) {
			t.Errorf("%q: %v for a link, %v for a file", p, GitRefuses(p, true), GitRefuses(p, false))
		}
	}
	for _, p := range []string{
		"a", ".gitignore", ".gitattributes", "git", "git~2", "x.git", ".git~1", ".gita", "a.git/b", "gitmod~5", "gi7eba~0", "gi7ebb~1",
		"gi7eba~", ".gitmodules2", "g\u200cit", "...",
	} {
		if GitRefuses(p, true) {
			t.Errorf("%q is refused", p)
		}
	}
}

func TestNamesInAnotherCase(t *testing.T) {
	c := CaseNames{}
	for _, one := range []struct {
		path  string
		clash bool
	}{
		{"a/b", false}, {"a/c", false}, {"a", false}, {"a/B", true}, {"A", true}, {"A/x", true}, {"a/x", false},
		{"\u00e9/\u212a", false}, {"\u00c9/z", true}, {"\u00e9/k", true}, {"ab", false},
	} {
		if got := c.Clash(one.path); got != one.clash {
			t.Errorf("%q: %v", one.path, got)
		}
	}
}
