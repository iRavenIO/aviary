package policy

import (
	"slices"
	"strings"
)

// Class says who may name a key.
type Class string

// A policy may name a key of the class policy. One of the class preference is the person's own.
const (
	ClassPolicy     Class = "policy"
	ClassPreference Class = "preference"
)

// Merge is the list rule of a key that holds a list.
type Merge string

// The list rules. A key without one holds no list, or one that takes no limit.
const (
	MergeAdd     Merge = "add"
	MergeCeiling Merge = "ceiling"
	MergeReplace Merge = "replace"
)

// Place is where a run can be.
type Place string

// The places. Everywhere stands in the key table for a key that has a meaning in both.
const (
	Mac        Place = "mac"
	Cluster    Place = "cluster"
	Everywhere Place = "both"
)

// Part says which runs have a key: every run, or only the run of an agent.
type Part string

// The parts.
const (
	PartRun   Part = "run"
	PartAgent Part = "agent"
)

// Order says which of two values of a key is the stricter one (contract, section 7).
type Order string

// The orders. OrderChains goes with [Key.Chains].
const (
	OrderNone   Order = "none"
	OrderLower  Order = "lower"
	OrderHigher Order = "higher"
	OrderMore   Order = "more"
	OrderFewer  Order = "fewer"
	OrderChains Order = "chains"
)

// Key is a row of the key table. The table is made from schemas/ and never written by hand.
type Key struct {
	// Path has its steps between dots; * stands for any one step.
	Path  string
	Class Class
	Merge Merge
	// Levels has the letters of the levels that may set the key: G Global, A agent, P project, R run.
	Levels string
	// Number: the key holds a number, so it takes a range.
	Number bool
	// The rest is empty for a preference.
	Applies  Place
	Part     Part
	Order    Order
	OrderWhy string
	// Chains go from the strictest value to the most open one.
	Chains [][]Value
	// Unwritten is the built-in value of a key with an order: what holds when nothing is written. It is
	// absent for a key that nothing then limits, such as run.agent.mcp.allow.
	Unwritten Value
}

// AppliesIn says whether the key has a meaning in the place.
func (k Key) AppliesIn(place Place) bool {
	return k.Applies == Everywhere || k.Applies == place || k.Applies == ""
}

// Keys gives the whole table, sorted by path.
func Keys() []Key {
	var keys []Key
	var walk func(s *schema)
	walk = func(s *schema) {
		if s.key != nil {
			key := *s.key
			key.Chains = nil
			for _, chain := range s.key.Chains {
				key.Chains = append(key.Chains, slices.Clone(chain))
			}
			keys = append(keys, key)
		}
		for _, m := range s.members {
			walk(m.value)
		}
		if s.open != nil {
			walk(s.open)
		}
	}
	walk(settingsSchema)
	slices.SortFunc(keys, func(a, b Key) int { return strings.Compare(a.Path, b.Path) })
	return keys
}

// spot is a step on the way down the settings: the part of the schema there, if there is one, and
// the levels that may set it.
type spot struct {
	schema *schema
	levels string
}

var root = spot{schema: settingsSchema}

// step goes to the member of that name.
// Which levels may set a key whose row has no levels, and a name the schemas do not have.
// Nobody but the policy and the built-in defaults may set such a name. A key takes the levels of the
// nearest key above it that has some, because the schemas write the levels of a whole map in one place.
func (s spot) step(name string) spot {
	if s.schema == nil {
		return spot{}
	}
	below := s.schema.member(name)
	if below == nil {
		below = s.schema.open
	}
	if below == nil {
		return spot{}
	}
	if below.levels != "" {
		return spot{schema: below, levels: below.levels}
	}
	return spot{schema: below, levels: s.levels}
}

func (s spot) key() *Key {
	if s.schema == nil {
		return nil
	}
	return s.schema.key
}

func (s spot) is(path string) bool { return s.key() != nil && s.key().Path == path }

// spotAt goes down a path of names.
func spotAt(names []string) spot {
	at := root
	for _, name := range names {
		at = at.step(name)
	}
	return at
}
