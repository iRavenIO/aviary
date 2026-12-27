package policy

import (
	"fmt"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

// schema is one part of the JSON schemas of the repository, with the facts of a key on it.
// schema_gen.go holds the parts, made from schemas/.
type schema struct {
	kind  Kind // Absent takes every value
	whole bool
	// low and high are the ends of the range of a number.
	low, high float64
	hasHigh   bool
	hasLow    bool
	words     []string
	match     *textRule
	// names holds the rule for the names of a map that is open.
	names    *textRule
	members  []schemaMember // sorted by name
	required []string
	open     *schema
	items    *schema
	hint     string
	// levels are the letters of the levels that may set the key, and the keys below it.
	levels string
	key    *Key
}

type schemaMember struct {
	name  string
	value *schema
}

// textRule is a pattern of a schema. The regular expressions of Go know no "not this ahead", so the
// generator takes such a part from the beginning of a pattern and puts it into not.
type textRule struct {
	must *regexp.Regexp
	not  []*regexp.Regexp
}

func pattern(must string, not ...string) *textRule {
	rule := &textRule{must: regexp.MustCompile(must)}
	for _, text := range not {
		rule.not = append(rule.not, regexp.MustCompile(text))
	}
	return rule
}

func (t *textRule) fits(text string) bool {
	return t == nil || t.must.MatchString(text) &&
		!slices.ContainsFunc(t.not, func(not *regexp.Regexp) bool { return not.MatchString(text) })
}

func (s *schema) member(name string) *schema {
	at, found := slices.BinarySearchFunc(s.members, name, func(m schemaMember, name string) int {
		return strings.Compare(m.name, name)
	})
	if !found {
		return nil
	}
	return s.members[at].value
}

const manyFaults = 100

// check adds every fault of the value to faults.
func (s *schema) check(v Value, path Path, faults []Fault) []Fault {
	fail := func(reason string) {
		if s.hint != "" {
			reason += "; " + s.hint
		}
		faults = append(faults, Fault{Path: path, Line: v.Line(), Reason: reason})
	}
	switch {
	case s.kind != Absent && v.kind != s.kind:
		fail(v.shown() + " is not " + s.kind.name())
		return faults
	case s.whole && !v.whole():
		fail(v.shown() + " is not a whole number")
	case s.hasLow && v.num < s.low || s.hasHigh && v.num > s.high:
		fail(v.shown() + " is not " + s.span())
	case s.words != nil && !(v.kind == Text && slices.ContainsFunc(s.words, func(w string) bool { return sameText(w, v.text) })):
		fail(v.shown() + " is not one of " + strings.Join(s.words, ", "))
	case v.kind == Text && !s.match.fits(v.text):
		fail(v.shown() + " does not have the form of this key")
	}
	if s.items != nil {
		for i, item := range v.items() {
			faults = s.items.check(item, path.Index(i), faults)
		}
	}
	if s.kind != Map {
		return faults
	}
	for _, m := range v.members() {
		at := path.Key(m.Name)
		line := m.Value.Line()
		below := s.member(m.Name)
		if below == nil && s.open != nil {
			below = s.open
			if !s.names.fits(m.Name) {
				faults = append(faults, Fault{Path: at, Line: line, Reason: "the name " + quoted(m.Name) + " does not have the form of a name here"})
			}
		}
		if below == nil {
			reason := "no key of this name"
			// A file of nothing but wrong names must not cost a list of the right ones for each.
			if len(faults) < manyFaults {
				known := make([]string, len(s.members))
				for i, m := range s.members {
					known[i] = m.name
				}
				reason += "; the keys here are " + strings.Join(known, ", ")
			}
			faults = append(faults, Fault{Path: at, Line: line, Reason: reason})
			continue
		}
		faults = below.check(m.Value, at, faults)
	}
	for _, name := range s.required {
		if v.Get(name).kind == Absent {
			fail("the key " + name + " is missing")
		}
	}
	return faults
}

func (s *schema) span() string {
	show := func(f float64) string { return strconv.FormatFloat(f, 'f', -1, 64) }
	switch {
	case !s.hasHigh:
		return "at least " + show(s.low)
	case !s.hasLow:
		return "at most " + show(s.high)
	}
	return fmt.Sprintf("from %s to %s", show(s.low), show(s.high))
}

func (k Kind) name() string {
	return [...]string{"no value", "null", "true or false", "a number", "a text", "a list", "a map"}[min(k, Map)]
}
