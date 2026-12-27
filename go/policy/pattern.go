package policy

import (
	"slices"
	"strings"
)

// patternSet holds the patterns of one limit, sorted by their form, so that the cost of an entry does
// not grow with their number.
type patternSet struct {
	hosts bool
	any   bool
	exact map[string]bool
	// domains has the d of each *.d, and folders each path that ends with a /.
	domains, folders textSet
}

// textSet finds the texts that an entry ends or begins with, by the lengths there are.
type textSet struct {
	texts map[string]bool
	sizes []int
}

func (s *textSet) add(text string) {
	if s.texts == nil {
		s.texts = map[string]bool{}
	}
	if s.texts[text] {
		return
	}
	s.texts[text] = true
	if at, known := slices.BinarySearch(s.sizes, len(text)); !known {
		s.sizes = slices.Insert(s.sizes, at, len(text))
	}
}

func newPatternSet(patterns []string, hosts bool) *patternSet {
	s := &patternSet{hosts: hosts, exact: map[string]bool{}}
	for _, p := range patterns {
		p = s.form(p)
		domain, isDomain := strings.CutPrefix(p, "*.")
		switch {
		case p == "*":
			s.any = true
		// A mark behind the *. belongs to the dot, so the text has another form.
		case isDomain && !joins(domain):
			if domain != "" && !strings.Contains(domain, "*") {
				s.domains.add(domain)
			}
		case p == "/" || len(p) > 1 && p[0] == '/' && p[len(p)-1] == '/' && !joins(p[1:]):
			s.folders.add(p)
		case p != "":
			s.exact[p] = true
		}
	}
	return s
}

// form gives a text in the form that two equal ones share.
func (s *patternSet) form(text string) string {
	if s.hosts {
		text = lower(text)
	}
	return normal(text)
}

// matches says whether one of the patterns matches the text of an entry.
func (s *patternSet) matches(entry string) bool {
	entry = s.form(entry)
	if entry == "" {
		return false
	}
	return s.any || s.exact[entry] || s.inDomain(entry) || s.inFolder(entry)
}

func (s *patternSet) inDomain(entry string) bool {
	for _, size := range s.domains.sizes {
		at := len(entry) - size
		if at < 2 {
			return false
		}
		if entry[at-1] == '.' && s.domains.texts[entry[at:]] {
			// An empty name in front is one in front of a longer domain too, so the first answer holds
			// unless that name stands inside the longer domain.
			if front := entry[:at-1]; front[0] != '.' && front[len(front)-1] != '.' && !strings.Contains(front, "..") {
				return true
			}
		}
	}
	return false
}

func (s *patternSet) inFolder(entry string) bool {
	for _, size := range s.folders.sizes {
		if size >= len(entry) {
			return false
		}
		if s.folders.texts[entry[:size]] && !joins(entry[size:]) && plainSteps(entry) {
			return true
		}
	}
	return false
}

// covers says whether the patterns match everything that the other pattern matches.
func (s *patternSet) covers(pattern string) bool {
	pattern = s.form(pattern)
	if s.any {
		return true
	}
	if domain, ok := strings.CutPrefix(pattern, "*."); ok && !joins(domain) {
		return s.domains.texts[domain] || s.inDomain(domain)
	}
	if pattern == "" || pattern == "*" {
		return false
	}
	// Two folders are one inside the other, or share nothing.
	return s.folders.texts[pattern] || s.exact[pattern] || s.inDomain(pattern) || s.inFolder(pattern)
}

// Matches says whether a pattern matches the text of an entry (contract, section 3). With hosts, case
// does not count.
func Matches(pattern, entry string, hosts bool) bool {
	return newPatternSet([]string{pattern}, hosts).matches(entry)
}

// plainSteps is true for a path from the root without a step . or .. and without an empty one, but for
// the one behind a / at the end.
// Whether a / with a combining mark behind it ends a step. A file system sees the / alone,
// so it does here, and /U/x/../ with a mark behind it walks out.
func plainSteps(path string) bool {
	path = strings.TrimPrefix(path, "/")
	for step, more := "", path != ""; more; {
		step, path, more = strings.Cut(path, "/")
		if step == "." || step == ".." || step == "" && more {
			return false
		}
	}
	return true
}
