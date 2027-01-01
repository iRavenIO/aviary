package policy

import (
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
)

// Table is the key table of a kind of document: which keys a document may name, what each holds, and which of two values is the
// stricter one. The one of Aviary is built in, and [Read] uses it. Another product makes its own with [NewTable] and reads
// its documents with [Table.Read]. They have the form, the three sections and the merge of a policy of Aviary.
//
// [MergeLayers], [Policy.Lock], [Key.Stricter] and the getters work for every kind. [Fold] and the gate know the levels of
// Aviary's settings, so they refuse a document of another kind. A Table does not change.
type Table struct {
	kind     string
	form     *schema
	settings *schema
}

// Row is a key of a [Table] with what it holds.
type Row struct {
	// Key has the Path, and for a list that a limit can judge the Merge MergeCeiling. An empty Class is ClassPolicy, and an
	// empty Order is OrderNone. OrderLower and OrderHigher are for numbers, OrderMore and OrderFewer for lists. Number follows
	// from Holds. Levels, Applies and Part mean nothing here.
	Key
	// Holds is Bool, Number, Text, or List, which is one of texts.
	Holds Kind
	// Words are the only texts that the key takes, or the only entries of the list. Empty: every text.
	Words []string
	// Whole: only whole numbers. Least and Most are the ends of the range, or nil.
	Whole       bool
	Least, Most *float64
}

var (
	// ErrTable says why a table cannot be used. It is a fault of the program and not of a document.
	ErrTable = errors.New("policy: no such key table")
	// ErrKinds says that two documents of different kinds cannot be one policy.
	ErrKinds = errors.New("the policies are of different kinds")

	kindName = regexp.MustCompile(`^[A-Z][A-Za-z0-9]{0,62}$`)
	stepName = regexp.MustCompile(`^(\*|[A-Za-z][A-Za-z0-9_-]{0,62})$`)
)

const (
	aviaryKind = "Policy"
	maxSteps   = 16
)

// aviary is the table that is made from the schemas of this repository.
var aviary = &Table{kind: aviaryKind, form: policySchema, settings: settingsSchema}

// NewTable makes the table of another kind. The kind is a name such as AccessPolicy; Policy is taken. An error is an
// [ErrTable].
func NewTable(kind string, rows ...Row) (*Table, error) {
	fail := func(format string, args ...any) (*Table, error) {
		return nil, fmt.Errorf("%w: %s", ErrTable, fmt.Sprintf(format, args...))
	}
	if !kindName.MatchString(kind) || kind == aviaryKind {
		return fail("%q cannot be the name of the kind", kind)
	}
	if len(rows) == 0 {
		return fail("%s has no key", kind)
	}
	form := *policySchema
	form.members = slices.Clone(policySchema.members)
	for i, m := range form.members {
		if m.name == "kind" {
			form.members[i].value = &schema{words: []string{kind}, kind: Text}
		}
	}
	t := &Table{kind: kind, form: &form, settings: &schema{kind: Map}}
	for _, row := range rows {
		leaf, err := row.schema()
		if err != nil {
			return fail("%s: %v", row.Path, err)
		}
		if err := t.settings.put(strings.Split(row.Path, "."), leaf); err != nil {
			return fail("%s: %v", row.Path, err)
		}
	}
	return t, nil
}

// Kind is the name of the kind.
func (t *Table) Kind() string { return t.kind }

// Keys gives the whole table, sorted by path.
func (t *Table) Keys() []Key { return t.settings.keys() }

// put sets a part below the map, and makes the maps above it.
func (s *schema) put(names []string, leaf *schema) error {
	for i, name := range names {
		last := i == len(names)-1
		at, found := slices.BinarySearchFunc(s.members, name, func(m schemaMember, name string) int {
			return strings.Compare(m.name, name)
		})
		below := s.open
		if name != "*" && found {
			below = s.members[at].value
		} else if name != "*" {
			below = nil
		}
		switch {
		case below != nil && (last || below.key != nil):
			return errors.New("the key is there twice, or one key is below another one")
		case below != nil:
			s = below
			continue
		case last:
			below = leaf
		default:
			below = &schema{kind: Map}
		}
		if name == "*" {
			s.open = below
		} else {
			s.members = slices.Insert(s.members, at, schemaMember{name, below})
		}
		s = below
	}
	return nil
}

// schema gives the part of the schema for the key, with a copy of everything that the caller could change.
func (r Row) schema() (*schema, error) {
	key := r.Key
	if key.Class == "" {
		key.Class = ClassPolicy
	}
	if key.Order == "" {
		key.Order = OrderNone
	}
	key.Number, key.Levels, key.Applies, key.Part = r.Holds == Number, "", "", ""
	key.Chains = nil
	for _, chain := range r.Chains {
		key.Chains = append(key.Chains, slices.Clone(chain))
	}
	s := &schema{kind: r.Holds, whole: r.Whole, key: &key}
	if r.Least != nil {
		s.low, s.hasLow = *r.Least, true
	}
	if r.Most != nil {
		s.high, s.hasHigh = *r.Most, true
	}
	words := slices.Clone(r.Words)
	if r.Holds == List {
		s.items = &schema{kind: Text, words: words}
	} else {
		s.words = words
	}
	steps := strings.Split(key.Path, ".")
	wrong := func(v Value) bool { return len(s.check(v, Path{}, nil)) > 0 }
	switch {
	case len(steps) > maxSteps || slices.ContainsFunc(steps, func(step string) bool { return !stepName.MatchString(step) }):
		return nil, errors.New("the path is no list of names with dots between them")
	case r.Holds != Bool && r.Holds != Number && r.Holds != Text && r.Holds != List:
		return nil, errors.New("a key holds true or false, a number, a text or a list")
	case key.Class != ClassPolicy && key.Class != ClassPreference:
		return nil, fmt.Errorf("no such class: %q", key.Class)
	case key.Merge != "" && (r.Holds != List || !slices.Contains([]Merge{MergeAdd, MergeCeiling, MergeReplace}, key.Merge)):
		return nil, fmt.Errorf("the list rule %q does not fit", key.Merge)
	case len(words) > 0 && r.Holds != Text && r.Holds != List:
		return nil, errors.New("only texts have words")
	case r.Holds != Number && (r.Whole || r.Least != nil || r.Most != nil):
		return nil, errors.New("only a number has a range")
	case r.Least != nil && r.Most != nil && *r.Least > *r.Most:
		return nil, errors.New("the range is empty")
	case key.Unwritten.kind != Absent && (key.Order == OrderNone || wrong(key.Unwritten)):
		return nil, errors.New("the built-in value is none of the key, or the key has no order")
	}
	switch key.Order {
	case OrderNone:
	case OrderLower, OrderHigher:
		if r.Holds != Number {
			return nil, errors.New("only numbers are lower or higher")
		}
	case OrderMore, OrderFewer:
		if r.Holds != List {
			return nil, errors.New("only a list has more or fewer entries")
		}
	case OrderChains:
		return s, chainsFit(key.Chains, wrong)
	default:
		return nil, fmt.Errorf("no such order: %q", key.Order)
	}
	if len(key.Chains) > 0 {
		return nil, errors.New("chains without the order chains")
	}
	return s, nil
}

// chainsFit refuses chains that say two things of one pair of values.
func chainsFit(chains [][]Value, wrong func(Value) bool) error {
	if len(chains) == 0 {
		return errors.New("the order has no chains")
	}
	before := map[[2]string]bool{}
	for _, chain := range chains {
		if len(chain) < 2 || slices.ContainsFunc(chain, wrong) {
			return errors.New("a chain has two values or more, and each is one of the key")
		}
		for i, a := range chain {
			for _, b := range chain[i+1:] {
				pair := [2]string{a.identity(), b.identity()}
				if pair[0] == pair[1] || before[[2]string{pair[1], pair[0]}] {
					return errors.New("the chains contradict each other")
				}
				before[pair] = true
			}
		}
	}
	return nil
}

// ours is true for the table of Aviary, and for no table, which a policy of no place has.
func (t *Table) ours() bool { return t == nil || t == aviary }

func (t *Table) root() spot {
	if t == nil {
		return root
	}
	return spot{schema: t.settings}
}

// at goes down a path of names.
func (t *Table) at(names []string) spot {
	at := t.root()
	for _, name := range names {
		at = at.step(name)
	}
	return at
}

// hosts is true for the lists whose patterns are hosts.
func (t *Table) hosts(names []string) bool {
	at := t.at(names)
	return t.ours() && (at.is("run.network.allow") || at.is("run.network.tlsPassthrough") || at.is("mcp.servers.*.hosts"))
}

// takesPatterns is true for the lists whose entries a limit judges.
func (t *Table) takesPatterns(key *Key) bool {
	return key.Merge == MergeCeiling ||
		t.ours() && (key.Path == "access.kinds" || key.Path == "access.answers" || key.Path == "run.agent.args")
}
