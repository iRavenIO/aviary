package policy

import "math"

// Lock is what a policy says about a key before any fold (contract, section 5).
type Lock struct {
	// Locked: nobody below the policy can change the key. A list that a person may add to is not locked.
	Locked bool
	// Choices are the values of a set, as texts.
	Choices []string
	// Minimum and Maximum are the ends of a range, for whole numbers.
	Minimum, Maximum *int64
}

// Lock gives what the policy says about the key, and false when it says nothing. A nil Policy locks
// every key.
func (p *Policy) Lock(path Path) (Lock, bool) {
	if !p.usable() {
		return Lock{Locked: true}, true
	}
	names, plain := path.names()
	if !plain || p.state == none {
		return Lock{}, false
	}
	var lock Lock
	_, forced := p.forced(names)
	key := p.table.at(names).key()
	lock.Locked = forced && (key == nil || key.Merge != MergeAdd && key.Merge != MergeCeiling)
	limit, limited := p.limits.find(names)
	switch {
	case !limited || limit.form == formPatterns:
		limited = false
	case limit.form == formValues:
		for _, v := range limit.values {
			lock.Choices = append(lock.Choices, v.plain())
		}
	default:
		lock.Minimum, lock.Maximum = wholeEnd(limit.min, math.Ceil), wholeEnd(limit.max, math.Floor)
	}
	return lock, forced || limited || p.defaults.under(names...).kind != Absent
}

func wholeEnd(end *float64, round func(float64) float64) *int64 {
	if end == nil {
		return nil
	}
	whole := int64(round(*end))
	return &whole
}

// forced gives the value that the policy forces for a key: the one it writes, else the one that a
// forced profile sets, held to the limit of the key as the fold holds it.
func (p *Policy) forced(names []string) (Value, bool) {
	if v := p.force.under(names...); v.kind != Absent {
		return v, true
	}
	if !p.table.ours() {
		return Value{}, false
	}
	name, _ := p.force.under("run", "profile").Text()
	given, known := profileOf(name)
	if !known {
		return Value{}, false
	}
	v := given.settings(0).under(names...)
	if v.kind == Absent || v.kind == Map {
		return v, false
	}
	if limit, ok := p.limits.find(names); ok && limit.form != formPatterns && !limit.Allows(v) {
		if first, ok := limit.first(); ok {
			return first, true
		}
	}
	return v, true
}
