package policy

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
)

// Limit is what allow says about one key: a set of values, a range, or patterns for the entries of a
// list. The methods Values, Range and Patterns give one of the three.
type Limit struct {
	names    []string
	form     limitForm
	values   []Value
	min, max *float64
	patterns []string
	line     int
	// reason stands in place of the limit in a message, for one the policy implies.
	reason string
	// known and set hold the values and the patterns for a quick look.
	known map[string]bool
	set   *patternSet
}

type limitForm uint8

const (
	formValues limitForm = iota
	formRange
	formPatterns
)

// valueLimit makes a limit of values.
func valueLimit(names []string, values []Value) Limit {
	l := Limit{names: names, form: formValues, values: values, known: map[string]bool{}}
	for _, v := range values {
		l.known[v.identity()] = true
	}
	return l
}

func rangeLimit(names []string, least, most *float64) Limit {
	return Limit{names: names, form: formRange, min: least, max: most}
}

func patternLimit(names, patterns []string) Limit {
	at := spotAt(names)
	hosts := at.is("run.network.allow") || at.is("run.network.tlsPassthrough") || at.is("mcp.servers.*.hosts")
	return Limit{names: names, form: formPatterns, patterns: patterns, set: newPatternSet(patterns, hosts)}
}

// Key gives the key as the policy writes it, such as mcp.servers.*.way.
func (l Limit) Key() string { return strings.Join(l.names, ".") }

// Values gives the values of a set.
func (l Limit) Values() ([]Value, bool) { return slices.Clone(l.values), l.form == formValues }

// Range gives the ends of a range. An end that is not written is nil.
func (l Limit) Range() (least, most *float64, ok bool) {
	return copied(l.min), copied(l.max), l.form == formRange
}

// Patterns gives the patterns. None at all means that no entry is allowed.
func (l Limit) Patterns() ([]string, bool) {
	return append([]string{}, l.patterns...), l.form == formPatterns
}

func copied(number *float64) *float64 {
	if number == nil {
		return nil
	}
	out := *number
	return &out
}

// Allows says whether a value that is no list is inside a set or a range. Nothing is inside patterns.
func (l Limit) Allows(v Value) bool {
	switch l.form {
	case formValues:
		return v.kind != List && v.kind != Map && l.known[v.identity()]
	case formRange:
		return v.kind == Number && (l.min != nil || l.max != nil) &&
			(l.min == nil || v.num >= *l.min) && (l.max == nil || v.num <= *l.max)
	}
	return false
}

// AllowsEntry says whether an entry of a list matches one of the patterns.
func (l Limit) AllowsEntry(entry Value) bool {
	if l.form != formPatterns || l.set == nil {
		return false
	}
	text, ok := entryText(entry)
	return ok && l.set.matches(text)
}

// entryText is the text that patterns judge an entry by.
func entryText(entry Value) (string, bool) {
	switch {
	case entry.kind == Text:
		return entry.text, true
	case entry.whole():
		return entry.plain(), true
	case entry.kind == Map:
		return entry.Get("host").Text()
	}
	return "", false
}

// first is the value that stands in when every other one was refused.
func (l Limit) first() (Value, bool) {
	switch {
	case l.form == formValues && len(l.values) > 0:
		return l.values[0], true
	case l.form == formRange && l.min != nil:
		return numberOf(*l.min), true
	case l.form == formRange && l.max != nil:
		return numberOf(*l.max), true
	}
	return Value{}, false
}

// String says in words what is allowed. A long limit is cut.
func (l Limit) String() string {
	const most = 8
	number := func(f *float64) string { return strconv.FormatFloat(*f, 'f', -1, 64) }
	list := func(size int, show func(int) string) string {
		var shown []string
		for i := range min(size, most) {
			shown = append(shown, show(i))
		}
		if size > most {
			shown = append(shown, fmt.Sprintf("and %d more", size-most))
		}
		return strings.Join(shown, ", ")
	}
	switch {
	case l.reason != "":
		return l.reason
	case l.form == formValues:
		return "allowed: " + list(len(l.values), func(i int) string { return l.values[i].shown() })
	case l.form == formPatterns && len(l.patterns) == 0:
		return "no entry is allowed"
	case l.form == formPatterns:
		return "an entry must match one of " + list(len(l.patterns), func(i int) string { return quoted(l.patterns[i]) })
	case l.min != nil && l.max != nil:
		return "allowed: " + number(l.min) + " to " + number(l.max)
	case l.min != nil:
		return "allowed: at least " + number(l.min)
	case l.max != nil:
		return "allowed: at most " + number(l.max)
	}
	return "nothing is allowed"
}

// limits finds the limit of a key: the one written for exactly that path, else the first one whose *
// fits.
type limits struct {
	list  []Limit
	exact map[string]int
	stars []int
}

func (l *limits) add(limit Limit) {
	at := len(l.list)
	l.list = append(l.list, limit)
	if slices.Contains(limit.names, "*") {
		l.stars = append(l.stars, at)
	}
	if l.exact == nil {
		l.exact = make(map[string]int)
	}
	l.exact[joined(limit.names)] = at
}

func (l *limits) find(names []string) (Limit, bool) {
	if len(l.list) == 0 {
		return Limit{}, false
	}
	if at, ok := l.exact[joined(names)]; ok {
		return l.list[at], true
	}
	for _, at := range l.stars {
		if overlap(l.list[at].names, names) {
			return l.list[at], true
		}
	}
	return Limit{}, false
}

func joined(names []string) string { return normal(strings.Join(names, "\x00")) }

// overlap says whether two paths can name one key. A * equals every step on either side.
func overlap(a, b []string) bool {
	return slices.EqualFunc(a, b, func(x, y string) bool { return x == "*" || y == "*" || sameText(x, y) })
}
