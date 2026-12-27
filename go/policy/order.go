package policy

import (
	"math"
	"slices"
	"strconv"
	"strings"
)

// sizeOfProfile are the keys that take their value from the VM profile when they are not written.
var sizeOfProfile = map[string]bool{"run.vm.cpus": true, "run.vm.memory": true}

// Stricter gives the stricter one of two values of a key, by the order of the key table (contract,
// section 7). It is false when the table knows none. For two lists that both have entries of their own
// it is a new list.
//
// An absent value means that nothing is written, so it counts as Unwritten. When the key has no such
// value, nothing limits it, and any other value is stricter. Only the size of the machine is another
// case: not written it is that of the VM profile, which this package does not know, so there is no
// answer. This is not the rule for a policy that says
// nothing about a key: such a one has no say, and [MergeLayers] does not ask here about it.
func (k Key) Stricter(a, b Value) (Value, bool) {
	if a.kind == Absent {
		a = k.Unwritten
	}
	if b.kind == Absent {
		b = k.Unwritten
	}
	switch {
	case a.Equal(b):
		return a, true
	case k.Order == OrderNone || k.Order == "":
		return Value{}, false
	case (a.kind == Absent || b.kind == Absent) && sizeOfProfile[k.Path]:
		return Value{}, false
	case a.kind == Absent:
		return b, true
	case b.kind == Absent:
		return a, true
	}
	switch k.Order {
	case OrderLower, OrderHigher:
		x, xOK := amount(a)
		y, yOK := amount(b)
		if !xOK || !yOK {
			return Value{}, false
		}
		if x == y || (x < y) == (k.Order == OrderLower) {
			return a, true
		}
		return b, true
	case OrderMore, OrderFewer:
		if a.kind != List || b.kind != List {
			return Value{}, false
		}
		return both(a, b, k.Order == OrderMore), true
	case OrderChains:
		for _, chain := range k.Chains {
			x, y := slices.IndexFunc(chain, a.Equal), slices.IndexFunc(chain, b.Equal)
			if x >= 0 && y >= 0 {
				return chain[min(x, y)], true
			}
		}
	}
	return Value{}, false
}

// amount is the number of a value: a number itself, or the bytes of a size such as 8 GB.
func amount(v Value) (float64, bool) {
	if v.kind == Number {
		return v.num, true
	}
	text, _ := v.Text()
	unit := 0.0
	digits, isMB := strings.CutSuffix(text, "MB")
	if isMB {
		unit = 1 << 20
	} else if digits, isMB = strings.CutSuffix(text, "GB"); isMB {
		unit = 1 << 30
	}
	digits = strings.TrimSuffix(digits, " ")
	if unit == 0 || !onlyOf(digits, "0123456789") {
		return 0, false
	}
	number, err := strconv.ParseFloat(digits, 64)
	return number * unit, err == nil && !math.IsInf(number*unit, 0)
}

// both gives all entries of two lists, or the common ones, in the order of the first list and then of
// the second. Each entry comes once.
func both(a, b Value, all bool) Value {
	inB := map[string]bool{}
	for _, entry := range b.items() {
		inB[entry.identity()] = true
	}
	seen := map[string]bool{}
	var entries []Value
	add := func(entry Value, wanted bool) {
		if key := entry.identity(); !seen[key] && (wanted || inB[key]) {
			seen[key] = true
			entries = append(entries, entry)
		}
	}
	for _, entry := range a.items() {
		add(entry, all)
	}
	if all {
		for _, entry := range b.items() {
			add(entry, true)
		}
	}
	return listOf(entries)
}
