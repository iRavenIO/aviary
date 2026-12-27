package policy

import (
	"errors"
	"slices"
	"strconv"
	"strings"
)

// Path says where a value stands: names, and places in lists. The zero Path is the root. A Path does
// not change; a longer one shares the steps of the shorter one.
type Path struct{ last *step }

type step struct {
	before *step
	name   string
	index  int
	kind   stepKind
}

type stepKind uint8

const (
	nameStep stepKind = iota
	indexStep
	// limitStep is a name of allow, which stands in a path as it is written, with its dots.
	limitStep
)

// Key gives the path of the member of that name.
func (p Path) Key(name string) Path { return Path{&step{before: p.last, name: name}} }

// Index gives the path of an entry of a list. The first one is 0.
func (p Path) Index(index int) Path {
	return Path{&step{before: p.last, index: index, kind: indexStep}}
}

func (p Path) limit(key string) Path {
	return Path{&step{before: p.last, name: key, kind: limitStep}}
}

// KeyPath gives a path of names.
func KeyPath(names ...string) Path {
	var p Path
	for _, name := range names {
		p = p.Key(name)
	}
	return p
}

func (p Path) steps() []*step {
	var steps []*step
	for s := p.last; s != nil; s = s.before {
		steps = append(steps, s)
	}
	slices.Reverse(steps)
	return steps
}

// names gives the steps when all are names.
func (p Path) names() ([]string, bool) {
	var names []string
	for _, s := range p.steps() {
		if s.kind != nameStep {
			return nil, false
		}
		names = append(names, s.name)
	}
	return names, true
}

// String writes the path as the contract does: names between dots, a name with an odd character as
// ["name"], and the place of an entry as [0].
func (p Path) String() string {
	var out strings.Builder
	for _, s := range p.steps() {
		switch {
		case s.kind == indexStep:
			out.WriteString("[" + strconv.Itoa(s.index) + "]")
		case s.kind == nameStep && !bare(s.name):
			escaped := strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s.name)
			out.WriteString(`["` + escaped + `"]`)
		default:
			if out.Len() > 0 {
				out.WriteByte('.')
			}
			out.WriteString(s.name)
		}
	}
	return out.String()
}

func bare(name string) bool {
	return name != "" && !strings.ContainsFunc(name, func(r rune) bool {
		return r < 0x20 || r == 0x7F || strings.ContainsRune(`.[]"\`, r)
	})
}

var errPath = errors.New("not a key path")

// ParsePath reads a path in the form that String writes.
func ParsePath(text string) (Path, error) {
	var p Path
	for first := true; first || text != ""; first = false {
		if strings.HasPrefix(text, "[") {
			var err error
			if p, text, err = bracket(p, text[1:]); err != nil {
				return Path{}, err
			}
		} else {
			end := strings.IndexAny(text, ".[")
			if end < 0 {
				end = len(text)
			}
			if !bare(text[:end]) {
				return Path{}, errPath
			}
			p, text = p.Key(text[:end]), text[end:]
		}
		if rest, dot := strings.CutPrefix(text, "."); dot {
			if text = rest; text == "" || text[0] == '[' {
				return Path{}, errPath
			}
		} else if text != "" && text[0] != '[' {
			return Path{}, errPath
		}
	}
	return p, nil
}

// bracket reads the rest of a step behind its opening bracket.
func bracket(p Path, text string) (Path, string, error) {
	if !strings.HasPrefix(text, `"`) {
		digits, rest, closed := strings.Cut(text, "]")
		index, err := strconv.ParseUint(digits, 10, 31)
		if !closed || err != nil || digits != strconv.FormatUint(index, 10) {
			return Path{}, "", errPath
		}
		return p.Index(int(index)), rest, nil
	}
	var name strings.Builder
	for i := 1; i < len(text); i++ {
		switch text[i] {
		case '\\':
			if i++; i == len(text) || text[i] != '\\' && text[i] != '"' {
				return Path{}, "", errPath
			}
			name.WriteByte(text[i])
		case '"':
			rest, closed := strings.CutPrefix(text[i+1:], "]")
			if !closed {
				return Path{}, "", errPath
			}
			return p.Key(name.String()), rest, nil
		default:
			name.WriteByte(text[i])
		}
	}
	return Path{}, "", errPath
}
