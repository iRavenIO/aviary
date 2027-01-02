package policy

import (
	"fmt"
	"slices"
	"strings"
)

// Layer is one of the policies that hold for a run at the same time.
type Layer struct {
	// Source says where the policy comes from, in the words of the program. It names the policy in a
	// conflict beside the id.
	Source string
	Policy *Policy
	// Sent is true for a policy that the client of the run sent. Such a policy can make a run stricter
	// and never takes the place of one that the place itself has.
	Sent bool
}

func (l Layer) name() string {
	return fmt.Sprintf("%s (policy %s, version %d)", l.Source, l.Policy.id, l.Policy.version)
}

// Conflict is a key on which two policies cannot both hold.
type Conflict struct {
	// Path is the key. It is empty when the documents themselves are in conflict.
	Path Path
	// Between has the two layers.
	Between [2]Layer
	Reason  string
}

// ConflictError says that no run can start under the policies together. Nothing was chosen between
// them.
type ConflictError struct {
	// Conflicts has at least one.
	Conflicts []Conflict
}

func (e *ConflictError) Error() string {
	const most = 8
	var out strings.Builder
	out.WriteString("the policies cannot hold together")
	for i, c := range e.Conflicts {
		if i == most {
			fmt.Fprintf(&out, "; and %d more", len(e.Conflicts)-most)
			break
		}
		at := c.Path.String()
		if at != "" {
			at += ": "
		}
		fmt.Fprintf(&out, "; %s%s, between %s and %s", at, c.Reason, c.Between[0].name(), c.Between[1].name())
	}
	return out.String()
}

// Layers gives the policies that this one was merged from. The log of a run names each. It is empty for
// a policy that [Read] gave.
func (p *Policy) Layers() []Layer {
	if p == nil {
		return nil
	}
	return slices.Clone(p.layers)
}

// MergeLayers makes one policy of several, by ADR 0014: between two policies the stricter value holds. The
// layers come with the strongest first. The error is a [ConflictError], [ErrNoAnswer] when one of
// the policies was not read, or [ErrKinds]. Without a policy in any layer it gives [NoPolicy].
//
// The merged policy goes to [Fold] and to the gate like any other. Its Warnings tell what of the
// presets did not hold.
func MergeLayers(layers ...Layer) (*Policy, error) { return MergeOptions{}.Merge(layers...) }

// MergeOptions say how [MergeLayers] goes about a conflict. The zero value refuses every one.
type MergeOptions struct {
	// CloseKeys closes the one key of a conflict between forced values in place of refusing the run (ADR 0020): the key gets
	// its strictest value, when there is one that every order of the key begins with and every limit allows.
	// [Policy.Closed] names the keys.
	CloseKeys bool
}

// Merge is [MergeLayers] with options.
func (o MergeOptions) Merge(layers ...Layer) (*Policy, error) {
	kept, err := distinct(layers)
	if err != nil {
		return nil, err
	}
	if len(kept) == 0 {
		return NoPolicy(), nil
	}
	if len(kept) == 1 {
		p := *kept[0].Policy
		p.layers = kept
		return &p, nil
	}
	table := kept[0].Policy.table
	if slices.ContainsFunc(kept, func(l Layer) bool { return l.Policy.table != table }) {
		return nil, ErrKinds
	}
	m := merger{options: o, table: table, layers: kept, governs: make([]bool, len(kept))}
	ids := make([]string, len(kept))
	for i, l := range kept {
		m.governs[i], ids[i] = table.ours() && l.Policy.governsAgent(), l.Policy.id
	}
	p := &Policy{table: table, state: valid, id: strings.Join(ids, ", "), layers: kept}
	p.force = m.force()
	m.limit(&p.limits)
	p.defaults, p.leftOut = m.presets(&p.limits)
	if len(m.conflicts) > 0 {
		return nil, &ConflictError{Conflicts: m.conflicts}
	}
	p.warnings, p.closed = m.warnings, m.closed
	return p, nil
}

// distinct leaves out the layers without a policy and the ones that came twice.
func distinct(layers []Layer) ([]Layer, error) {
	var all []Layer
	for _, l := range layers {
		switch {
		case !l.Policy.usable():
			return nil, ErrNoAnswer
		case len(l.Policy.layers) > 0:
			for _, inner := range l.Policy.layers {
				inner.Sent = inner.Sent || l.Sent
				all = append(all, inner)
			}
		case l.Policy.state == valid:
			all = append(all, l)
		}
	}
	gone := make([]bool, len(all))
	var conflicts []Conflict
	for i, a := range all {
		for j := range i {
			b := all[j]
			if gone[i] || gone[j] || !sameText(a.Policy.id, b.Policy.id) {
				continue
			}
			switch {
			case a.Policy.digest == b.Policy.digest:
				gone[i] = true
				all[j].Sent = a.Sent && b.Sent
			case a.Policy.version == b.Policy.version:
				conflicts = append(conflicts, Conflict{Between: [2]Layer{b, a}, Reason: "two documents have the same id and version and other bytes"})
			// The newer one takes the place of the older one, but for one that the client sent: else
			// anybody could put away a policy of the place with its id and a high version.
			case a.Policy.version < b.Policy.version && (!b.Sent || a.Sent):
				gone[i] = true
			case a.Policy.version > b.Policy.version && (!a.Sent || b.Sent):
				gone[j] = true
			}
		}
	}
	if len(conflicts) > 0 {
		return nil, &ConflictError{Conflicts: conflicts}
	}
	var kept []Layer
	for i, l := range all {
		if !gone[i] {
			kept = append(kept, l)
		}
	}
	return kept, nil
}

type merger struct {
	table     *Table
	options   MergeOptions
	closed    []Conflict
	layers    []Layer
	governs   []bool
	conflicts []Conflict
	warnings  []Fault
	// forced has what holds of force, by key.
	forced map[string]*claims
}

// claims are the values of one key in a section of the layers.
type claims struct {
	written
	by []int
	// named has the layers of by that write the key itself. The others give it with a profile.
	named  []int
	values []Value
	// holder is the layer whose value holds, or the first one of a new list.
	holder int
}

func (m *merger) conflict(at Path, a, b int, reason string) {
	m.conflicts = append(m.conflicts, Conflict{Path: at, Between: [2]Layer{m.layers[a], m.layers[b]}, Reason: reason})
}

// collect gives the keys that the layers set in a section. A profile stands there with the keys it sets
// too, but for the ones that its document writes beside it. Each variable of run.env is a key.
// brings says whether the profile of a layer brings one of its keys; nil means it brings every one.
func (m *merger) collect(section func(*Policy) Value, brings func(layer int, profile Value, w written) bool) []*claims {
	var order []*claims
	found := map[string]*claims{}
	for i, l := range m.layers {
		add := func(w written, named bool) {
			key := joined(w.names)
			c := found[key]
			if c == nil {
				c = &claims{written: w}
				found[key] = c
				order = append(order, c)
			}
			c.by, c.values = append(c.by, i), append(c.values, w.value)
			if named {
				c.named = append(c.named, i)
			}
		}
		settings := section(l.Policy)
		reader := meaning{table: m.table}
		for _, w := range reader.keys(settings, "") {
			if !m.table.ours() || w.table != "run.env" {
				add(w, true)
				continue
			}
			for _, variable := range w.value.members() {
				names := append(slices.Clip(w.names), variable.Name)
				add(written{names: names, table: w.table, key: w.key, value: variable.Value}, true)
			}
		}
		profile := settings.under("run", "profile")
		name, _ := profile.Text()
		if given, known := profileOf(name); known && m.table.ours() {
			for _, w := range reader.keys(given.settings(0), "") {
				if settings.under(w.names...).kind == Absent && (brings == nil || brings(i, profile, w)) {
					add(w, false)
				}
			}
		}
	}
	return order
}

func (c *claims) path() Path { return KeyPath(c.names...) }

// row is the row of the table for the key.
func (c *claims) row() Key { return *c.key }

// first gives the first value that no other one is stricter than.
func (c *claims) first() int {
	row := c.row()
	return max(0, slices.IndexFunc(c.values, func(v Value) bool {
		return !slices.ContainsFunc(c.values, func(other Value) bool {
			best, known := row.Stricter(v, other)
			return known && !best.Equal(v)
		})
	}))
}

// strictest gives the value that is as strict as every other one. Without one it gives two layers whose
// values have no order.
func (c *claims) strictest() (v Value, between [2]int, ok bool) {
	row := c.row()
	c.holder = c.by[0]
	if row.Order == OrderMore || row.Order == OrderFewer {
		v = c.values[0]
		for i, other := range c.values[1:] {
			if v, ok = row.Stricter(v, other); !ok {
				return Value{}, [2]int{c.by[0], c.by[i+1]}, false
			}
		}
		return v, between, true
	}
	for i, candidate := range c.values {
		wins := true
		for j, other := range c.values {
			best, known := row.Stricter(candidate, other)
			if !known && between == [2]int{} {
				between = [2]int{c.by[i], c.by[j]}
			}
			wins = wins && known && best.Equal(candidate)
		}
		if wins {
			c.holder = c.by[i]
			return candidate, between, true
		}
	}
	return Value{}, between, false
}

// limitOf gives the limit that a layer sets for the values of the others.
func (m *merger) limitOf(layer int, names []string) (Limit, bool) {
	p := m.layers[layer].Policy
	if m.governs[layer] {
		if limit, ok := p.wayAround(names); ok {
			return limit, true
		}
	}
	if m.table.ours() && len(names) == 3 && names[0] == "run" && names[1] == "env" {
		names = names[:2]
	}
	return p.limits.find(names)
}

// outside gives the first layer whose limit the value breaks. The layers that set the key themselves
// are not asked: a document may go beyond its own rule for the agent.
func (m *merger) outside(c *claims, v Value) (layer int, limit Limit, broken bool) {
	for i := range m.layers {
		if slices.Contains(c.by, i) {
			continue
		}
		limit, ok := m.limitOf(i, c.names)
		if !ok {
			continue
		}
		if limit.form == formPatterns && v.kind == List {
			broken = slices.ContainsFunc(v.items(), func(entry Value) bool { return !limit.AllowsEntry(entry) })
		} else {
			broken = !limit.Allows(v)
		}
		if broken {
			return i, limit, true
		}
	}
	return 0, Limit{}, false
}

// presetOutside gives the first layer whose limit a preset breaks. A preset is no rule of its
// document, so the document's own limit holds for it as well, as the fold holds it for one document
// alone: a set or a range that is written there. The entries of a list are left to the fold.
func (m *merger) presetOutside(own int, names []string, v Value) (layer int, limit Limit, broken bool) {
	one := claims{written: written{names: names}, by: []int{own}}
	if layer, limit, broken = m.outside(&one, v); broken {
		return layer, limit, true
	}
	if limit, ok := m.layers[own].Policy.limits.find(names); ok && limit.form != formPatterns && !limit.Allows(v) {
		return own, limit, true
	}
	return 0, Limit{}, false
}

// outsideItsProfile gives the first layer whose own limit refuses a value that the layer gives only
// with a profile.
func (m *merger) outsideItsProfile(c *claims, v Value) (layer int, limit Limit, broken bool) {
	for _, i := range c.by {
		if slices.Contains(c.named, i) {
			continue
		}
		if limit, ok := m.layers[i].Policy.limits.find(c.names); ok && limit.form != formPatterns && !limit.Allows(v) {
			return i, limit, true
		}
	}
	return 0, Limit{}, false
}

// standingProfile gives the keys of the profile that the merged presets leave in force: the one of the
// profile presets that holds, or else the one that stands in for them.
func (m *merger) standingProfile(merged *limits) Value {
	if !m.table.ours() {
		return Value{}
	}
	names := []string{"run", "profile"}
	left := claims{written: written{names: names, table: "run.profile", key: m.table.at(names).key()}}
	for i, l := range m.layers {
		v := l.Policy.defaults.under(names...)
		if v.kind == Absent {
			continue
		}
		if _, _, broken := m.presetOutside(i, names, v); !broken {
			left.by, left.values = append(left.by, i), append(left.values, v)
		}
	}
	var v Value
	if len(left.values) > 0 {
		var ok bool
		if v, _, ok = left.strictest(); !ok {
			v = left.values[0]
		}
	} else if limit, ok := merged.find(names); ok {
		v, _ = limit.first()
	}
	name, _ := v.Text()
	if given, known := profileOf(name); known {
		return given.settings(0)
	}
	return Value{}
}

// closing gives the value that closes a key for everybody: no chain of the key begins with another one, and no limit
// refuses it.
func (m *merger) closing(c *claims) (Value, bool) {
	chains := c.row().Chains
	if !m.options.CloseKeys || len(chains) == 0 {
		return Value{}, false
	}
	v := chains[0][0]
	for _, chain := range chains {
		if !chain[0].Equal(v) {
			return Value{}, false
		}
	}
	_, _, outside := m.outside(c, v)
	_, _, own := m.outsideItsProfile(c, v)
	return v, !outside && !own
}

// force merges the forced values.
func (m *merger) force() Value {
	m.forced = map[string]*claims{}
	top := &slot{}
	for _, c := range m.collect((*Policy).Force, nil) {
		hold := func(v Value) {
			m.forced[joined(c.names)] = c
			top.put(c.names, v)
		}
		disagree := func(a, b int, reason string) {
			if v, ok := m.closing(c); ok {
				hold(v)
				m.closed = append(m.closed, Conflict{Path: c.path(), Between: [2]Layer{m.layers[a], m.layers[b]}, Reason: reason})
				return
			}
			m.conflict(c.path(), a, b, reason)
		}
		v, between, ok := c.strictest()
		if !ok {
			disagree(between[0], between[1], "both force the key, the values differ, and none of them is known to be stricter")
			continue
		}
		if layer, limit, broken := m.outside(c, v); broken {
			disagree(c.holder, layer, "one forces "+v.shown()+", which is outside the limit of the other; "+limit.String())
			continue
		}
		if layer, limit, broken := m.outsideItsProfile(c, v); broken {
			// No document names the value, so the fold gives the key the first allowed one.
			if len(c.named) == 0 {
				continue
			}
			disagree(c.named[0], layer, "one forces "+v.shown()+", which is outside the limit of the other; "+limit.String())
			continue
		}
		hold(v)
	}
	force, _ := top.finish(Path{}, nil)
	if !m.table.ours() {
		return force
	}
	m.rulesTakenAway()
	for _, f := range append(unusable(force), unusableBuild(force)...) {
		// Each document passed this alone, so it takes two to break it.
		names, _ := keyNames(f.Path)
		between := [2]int{0, 1}
		if c := m.forced[joined(names)]; c != nil && len(c.by) > 1 {
			between = [2]int{c.by[0], c.by[1]}
		}
		m.conflict(f.Path, between[0], between[1], "together: "+f.Reason)
	}
	return force
}

// rulesTakenAway finds the network rules that one document forces and another one takes away. The fold
// would keep them.
func (m *merger) rulesTakenAway() {
	disable := []string{"run", "network", "disable"}
	allow := []string{"run", "network", "allow"}
	for i, a := range m.layers {
		off := map[string]bool{}
		for _, entry := range a.Policy.force.under(disable...).items() {
			id, _ := entry.Text()
			off[normal(id)] = true
		}
		for j, b := range m.layers {
			if i == j || len(off) == 0 || b.Policy.force.under(disable...).kind != Absent {
				continue
			}
			for _, rule := range b.Policy.force.under(allow...).items() {
				if id, ok := rule.Get("id").Text(); ok && off[normal(id)] {
					m.conflict(KeyPath(allow...), j, i, "one forces the rule "+quoted(id)+", and the other one takes it away")
				}
			}
		}
	}
}

// put sets a value below a slot, and makes the maps above it.
func (s *slot) put(names []string, v Value) {
	for _, name := range names[:len(names)-1] {
		below := s.below[normal(name)]
		if below == nil {
			below = &slot{}
			s.set(name, below)
		}
		s = below
	}
	s.set(names[len(names)-1], &slot{leaf: v})
}

// limit merges the limits. Each key that a document names gets what all documents allow for it.
func (m *merger) limit(into *limits) {
	seen := map[string]bool{}
	merge := func(names []string) {
		if key := joined(names); seen[key] {
			return
		} else {
			seen[key] = true
		}
		var have Limit
		holder := -1
		for i := range m.layers {
			next, ok := m.limitOf(i, names)
			switch {
			case !ok:
			case holder < 0:
				have, holder = next, i
			default:
				if have, ok = m.common(names, have, next); !ok {
					m.conflict(KeyPath("allow").limit(strings.Join(names, ".")), holder, i, "the two limits have nothing in common")
					return
				}
			}
		}
		if holder >= 0 {
			have.names, have.line = names, 0
			into.add(have)
		}
	}
	for _, l := range m.layers {
		for _, limit := range l.Policy.limits.list {
			merge(limit.names)
		}
	}
	// A document that decides how the agent runs closes the arguments without a word. Another document
	// that opens them must not take that away.
	if slices.Contains(m.governs, true) {
		merge([]string{"run", "agent", "args"})
	}
}

// common gives the limit that allows what both allow. It is false when they share nothing. A list of
// patterns that is empty already closes the key, and that is no conflict.
func (m *merger) common(names []string, a, b Limit) (Limit, bool) {
	if a.form == formPatterns != (b.form == formPatterns) {
		return Limit{}, false
	}
	switch {
	case a.form == formPatterns:
		var patterns []string
		seen := map[string]bool{}
		// Two patterns are one inside the other, or they share no text.
		take := func(from, other Limit) {
			for _, p := range from.patterns {
				if key := from.set.form(p); !seen[key] && other.set.covers(p) {
					seen[key] = true
					patterns = append(patterns, p)
				}
			}
		}
		if len(a.patterns) > 0 && len(b.patterns) > 0 {
			take(a, b)
			take(b, a)
			if len(patterns) == 0 {
				return Limit{}, false
			}
		}
		limit := patternLimit(names, patterns, m.table.hosts(names))
		if len(patterns) == 0 {
			limit.reason = a.reason + b.reason
			if a.reason != "" {
				limit.reason = a.reason
			}
		}
		return limit, true
	case a.form == formRange && b.form == formRange:
		least, most := a.min, a.max
		if least == nil || b.min != nil && *b.min > *least {
			least = b.min
		}
		if most == nil || b.max != nil && *b.max < *most {
			most = b.max
		}
		return rangeLimit(names, least, most), least == nil || most == nil || *least <= *most
	case a.form == formRange:
		a, b = b, a
	}
	inside := func(from, other Limit) []Value {
		return slices.DeleteFunc(slices.Clone(from.values), func(v Value) bool { return !other.Allows(v) })
	}
	values := inside(a, b)
	if len(values) == 0 {
		return Limit{}, false
	}
	// The first value stands in for a refused one, so of the two first ones the stricter one leads.
	if other := inside(b, a); len(other) > 0 {
		if first, ok := m.table.at(names).key().Stricter(values[0], other[0]); ok {
			at := slices.IndexFunc(values, first.Equal)
			values = slices.Insert(slices.Delete(values, at, at+1), 0, first)
		}
	}
	return valueLimit(names, values), true
}

// presets merges the defaults. A preset is no rule, so a conflict takes it out and is told. It also
// gives the keys that lost every preset to a limit.
func (m *merger) presets(merged *limits) (Value, [][]string) {
	var leftOut [][]string
	top := &slot{}
	warn := func(c *claims, reason string) {
		m.warnings = append(m.warnings, Fault{Path: KeyPath("defaults").join(c.path()), Reason: reason})
	}
	standing := m.standingProfile(merged)
	// A profile that is outside a limit is left out. It still brings the keys that are not looser than
	// those of the standing profile and inside every limit.
	brings := func(layer int, profile Value, w written) bool {
		if _, _, broken := m.presetOutside(layer, []string{"run", "profile"}, profile); !broken {
			return true
		}
		if _, _, broken := m.presetOutside(layer, w.names, w.value); broken {
			return false
		}
		have := standing.under(w.names...)
		if have.kind == Absent {
			return true
		}
		best, known := w.key.Stricter(w.value, have)
		return known && best.Equal(w.value)
	}
	for _, c := range m.collect((*Policy).Defaults, brings) {
		left := claims{written: c.written}
		for i, v := range c.values {
			if layer, limit, broken := m.presetOutside(c.by[i], c.names, v); broken {
				warn(c, fmt.Sprintf("the preset %s of %s is left out: it is outside the limit of %s; %s",
					v.shown(), m.layers[c.by[i]].name(), m.layers[layer].name(), limit.String()))
				continue
			}
			left.by, left.values = append(left.by, c.by[i]), append(left.values, v)
		}
		if len(left.by) == 0 {
			leftOut = append(leftOut, c.names)
			continue
		}
		v, _, ok := left.strictest()
		if !ok {
			at := left.first()
			v = left.values[at]
			warn(c, fmt.Sprintf("the presets differ and none is known to be stricter; the one of %s holds", m.layers[left.by[at]].name()))
		}
		top.put(c.names, v)
	}
	defaults, _ := top.finish(Path{}, nil)
	return defaults, leftOut
}
