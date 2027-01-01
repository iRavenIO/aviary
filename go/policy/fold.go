package policy

import (
	"errors"
	"fmt"
	"slices"
	"strings"
)

// Level is where a value comes from (contract, section 4).
type Level string

// The levels from the lowest to the highest. A policy alone feeds LevelPolicyDefault and LevelPolicy.
const (
	LevelDefault       Level = "default"
	LevelPolicyDefault Level = "policyDefault"
	LevelGlobal        Level = "global"
	LevelAgent         Level = "agent"
	LevelProject       Level = "project"
	LevelProjectAgent  Level = "projectAgent"
	LevelRun           Level = "run"
	LevelPolicy        Level = "policy"
)

// rank gives the place in the order, or 0 for no level.
func (l Level) rank() int {
	return 1 + slices.Index([]Level{
		LevelDefault, LevelPolicyDefault, LevelGlobal, LevelAgent, LevelProject, LevelProjectAgent, LevelRun, LevelPolicy,
	}, l)
}

// letter is the letter of the level in the key table, or 0 for a level that may set every key.
func (l Level) letter() byte {
	switch l {
	case LevelGlobal:
		return 'G'
	case LevelAgent:
		return 'A'
	case LevelProject, LevelProjectAgent:
		return 'P'
	case LevelRun:
		return 'R'
	}
	return 0
}

// Settings is what one level sets, a map in the form of a settings file. An agent section of a
// project file comes as {run: ...}.
type Settings struct {
	Level Level
	Tree  Value
}

// Input is what is folded beside the policy.
type Input struct {
	// Levels come in any order. Two of one level fold in the order given.
	Levels []Settings
	// AgentRuleIDs are the ids of the network rules that belong to the agent. No level takes one away.
	AgentRuleIDs []string
	// BuiltInExcludes stand first in run.security.exclude.
	BuiltInExcludes []string
}

// Source says which level a value came from. An entry of a list that adds up has one of its own.
type Source struct {
	Path  Path
	Level Level
}

// Refused is a value that a fold left out.
type Refused struct {
	Level Level
	Path  Path
	// ByPolicy: the policy did it. The others break a rule that holds without a policy too.
	ByPolicy bool
	Reason   string
}

// Folded is what comes out of a fold.
type Folded struct {
	// Tree has the settings of the run.
	Tree Value
	// Sources has every value of the tree in its order.
	Sources []Source
	Refused []Refused
	// Dropped has the ids of the network rules that run.network.disable took away.
	Dropped []string
	// NotDisabled has the ids there that took nothing away, because the rule is forced or the agent's own.
	NotDisabled []string
	policy      *Policy
}

// Locked gives the paths that hold a value of the policy's force.
func (f Folded) Locked() []Path {
	var locked []Path
	for _, s := range f.Sources {
		if s.Level == LevelPolicy {
			locked = append(locked, s.Path)
		}
	}
	return locked
}

// ErrNoAnswer says that the policy was not made by [Read] or [NoPolicy], or that it is of another kind than the policy of a
// run. No run may start.
var ErrNoAnswer = errors.New("there is no policy to ask: the reading of it failed, or it is of another kind")

// Fold makes the settings of a run (contract, section 4). A program without a policy gives NoPolicy(). A
// nil Policy is an error, so that a policy nobody could read is not taken for none.
func Fold(p *Policy, in Input) (Folded, error) {
	if !p.answers() {
		return Folded{}, ErrNoAnswer
	}
	for _, s := range in.Levels {
		if s.Level.rank() == 0 {
			return Folded{}, fmt.Errorf("there is no level %s", quoted(string(s.Level)))
		}
	}
	defaults := p.defaults
	for {
		out, missing := foldOnce(p, defaults, in)
		// Each round gives at least one more key with a limit a value, so there is an end.
		if len(missing) == 0 {
			return out, nil
		}
		for _, m := range missing {
			defaults = withValue(defaults, m.names, m.value, m.limit)
		}
	}
}

type missing struct {
	names []string
	value Value
	limit Limit
}

// withValue gives settings with one more value. One that is there stays, unless the limit refuses it.
func withValue(settings Value, names []string, value Value, limit Limit) Value {
	if len(names) == 0 {
		if settings.kind == Absent || !limit.Allows(settings) {
			return value
		}
		return settings
	}
	if settings.kind == Absent {
		settings = mapOf()
	}
	if settings.kind != Map {
		return settings
	}
	members := settings.Members()
	at := slices.IndexFunc(members, func(m Member) bool { return sameText(m.Name, names[0]) })
	if at < 0 {
		at = len(members)
		members = append(members, Member{Name: names[0]})
	}
	members[at].Value = withValue(members[at].Value, names[1:], value, limit)
	return mapOf(members...).at(settings.Line())
}

func foldOnce(p *Policy, defaults Value, in Input) (Folded, []missing) {
	f := folder{policy: p, governs: p.governsAgent(), top: &slot{level: LevelDefault}}
	levels := slices.Clone(in.Levels)
	for _, s := range levels {
		if s.Level == LevelPolicyDefault || s.Level == LevelPolicy {
			f.refuse(s.Level, Path{}, false, "only the policy itself feeds this level")
		}
	}
	levels = slices.DeleteFunc(levels, func(s Settings) bool {
		return s.Level == LevelPolicyDefault || s.Level == LevelPolicy
	})
	if p.state == valid {
		levels = append(levels, Settings{LevelPolicyDefault, defaults}, Settings{LevelPolicy, p.force})
	}
	slices.SortStableFunc(levels, func(a, b Settings) int { return a.Level.rank() - b.Level.rank() })

	excludes := make([]Value, len(in.BuiltInExcludes))
	for i, text := range in.BuiltInExcludes {
		excludes[i] = textOf(text)
	}
	f.merge(f.top, within("run", within("security", within("exclude", listOf(excludes)))), root, Path{}, LevelDefault)
	for _, s := range levels {
		if s.Tree.kind != Map {
			f.refuse(s.Level, Path{}, false, "a level is a map, not "+s.Tree.kind.name())
			continue
		}
		f.profile(s)
		f.merge(f.top, s.Tree, root, Path{}, s.Level)
	}
	out := Folded{policy: p}
	out.Dropped, out.NotDisabled = f.disable(in.AgentRuleIDs)
	out.Tree, out.Sources = f.top.finish(Path{}, nil)
	out.Refused = f.refused
	var gone []missing
	seen := map[string]bool{}
	limited := f.limited
	if p.state == valid {
		for _, names := range p.leftOut {
			if limit, ok := p.limits.find(names); ok {
				limited = append(limited, limitedKey{names, limit})
			}
		}
	}
	for _, l := range limited {
		value, ok := l.limit.first()
		if key := joined(l.names); ok && !seen[key] && out.Tree.under(l.names...).kind == Absent {
			seen[key] = true
			// The key stays empty when a round before gave it the value already, which a lower level then
			// left no place for, or when the defaults have a value above it that is no map. A preset that
			// the limit refuses gives way to the value.
			had := defaults.under(l.names...)
			replaces := had.kind == Absent || !l.limit.Allows(had) && !had.Equal(value)
			if replaces && withValue(defaults, l.names, value, l.limit).under(l.names...).Equal(value) {
				gone = append(gone, missing{l.names, value, l.limit})
			}
		}
	}
	return out, gone
}

// slot is one value while it is folded: a value, a map, or a list that adds up over the levels.
type slot struct {
	level Level
	name  string
	at    int // the place in the map above
	leaf  Value
	// A map.
	below map[string]*slot
	order []*slot
	// A list that adds up.
	union   bool
	entries []entry
	byID    map[string]int
	seen    map[string]int
}

type entry struct {
	value Value
	level Level
}

func (s *slot) isMap() bool { return !s.union && s.leaf.kind == Absent }

func (s *slot) set(name string, below *slot) {
	key := normal(name)
	below.name = name
	if s.below == nil {
		s.below = map[string]*slot{}
	}
	if old := s.below[key]; old != nil {
		below.name, below.at = old.name, old.at
		s.order[old.at] = below
	} else {
		below.at = len(s.order)
		s.order = append(s.order, below)
	}
	s.below[key] = below
}

// add puts an entry into a list that adds up. In the list of network rules, an id takes the place of
// the same id. An entry that is there already becomes the policy's when the policy forces it.
func (s *slot) add(v Value, level Level, rules bool) {
	same := v.identity()
	if id, ok := v.Get("id").Text(); ok && rules {
		id = normal(id)
		at, known := s.byID[id]
		if !known {
			at = len(s.entries)
			s.entries = append(s.entries, entry{})
			if s.byID == nil {
				s.byID = map[string]int{}
			}
			s.byID[id] = at
		}
		s.entries[at] = entry{v, level}
		return
	}
	if at, known := s.seen[same]; known {
		if level == LevelPolicy {
			s.entries[at].level = level
		}
		return
	}
	if s.seen == nil {
		s.seen = map[string]int{}
	}
	s.seen[same] = len(s.entries)
	s.entries = append(s.entries, entry{v, level})
}

// finish gives the value of the slot and adds the sources.
func (s *slot) finish(path Path, sources []Source) (Value, []Source) {
	if s.union {
		sources = append(sources, Source{path, s.level})
		items := make([]Value, len(s.entries))
		for i, e := range s.entries {
			items[i] = e.value
			sources = append(sources, Source{path.Index(i), e.level})
		}
		return listOf(items), sources
	}
	if !s.isMap() {
		return s.leaf, append(sources, Source{path, s.level})
	}
	members := make([]Member, len(s.order))
	for i, below := range s.order {
		members[i].Name = below.name
		members[i].Value, sources = below.finish(path.Key(below.name), sources)
	}
	if len(members) == 0 && path.last != nil {
		sources = append(sources, Source{path, s.level})
	}
	return mapOf(members...), sources
}

type folder struct {
	policy  *Policy
	governs bool
	top     *slot
	refused []Refused
	// limited has the keys where a set or a range refused a value.
	limited []limitedKey
}

type limitedKey struct {
	names []string
	limit Limit
}

func (f *folder) refuse(level Level, path Path, byPolicy bool, reason string) {
	f.refused = append(f.refused, Refused{Level: level, Path: path, ByPolicy: byPolicy, Reason: reason})
}

// maySet says whether the level may set a key there. The project's section for one agent has the keys
// of run and no other.
func maySet(level Level, at spot, path Path) bool {
	letter := level.letter()
	if letter == 0 {
		return true
	}
	if level == LevelProjectAgent && !inRun(path) {
		return false
	}
	return strings.IndexByte(at.levels, letter) >= 0
}

func inRun(path Path) bool {
	first := path.last
	for first != nil && first.before != nil {
		first = first.before
	}
	return first != nil && first.name == "run"
}

// profile sets the keys of run.profile at its level. A key written beside it comes later and wins.
func (f *folder) profile(s Settings) {
	path := KeyPath("run", "profile")
	v := s.Tree.under("run", "profile")
	name, ok := v.Text()
	given, known := profileOf(name)
	if !ok || !known || !maySet(s.Level, spotAt([]string{"run", "profile"}), path) {
		return
	}
	if limit, ok := f.limitAt(s.Level, []string{"run", "profile"}, path); ok && !limit.Allows(v) {
		return
	}
	settings := given.settings(v.Line())
	if s.Level == LevelPolicy {
		settings = f.held(settings, s.Tree)
	}
	f.merge(f.top, settings, root, Path{}, s.Level)
}

// held gives the keys of a forced profile inside their limits. A value that only the profile gives,
// and that the limit of its key refuses, gives way to the first allowed one.
func (f *folder) held(settings, force Value) Value {
	var reader meaning
	for _, w := range reader.keys(settings, "") {
		limit, ok := f.policy.limits.find(w.names)
		if !ok || limit.form == formPatterns || limit.Allows(w.value) || force.under(w.names...).kind != Absent {
			continue
		}
		if first, ok := limit.first(); ok {
			f.refuse(LevelPolicy, KeyPath(w.names...), true, w.value.shown()+" is outside the limit of the policy; "+limit.String())
			settings = withValue(settings, w.names, first, limit)
		}
	}
	return settings
}

// limitAt gives the limit that a value of the level has to keep.
func (f *folder) limitAt(level Level, names []string, path Path) (Limit, bool) {
	if level == LevelPolicy || f.policy.state != valid {
		return Limit{}, false
	}
	if f.governs && level != LevelDefault && level != LevelPolicyDefault {
		if limit, ok := f.policy.wayAround(names); ok {
			return limit, true
		}
	}
	return f.policy.limits.find(names)
}

// governsAgent is true when the policy forces or limits how the agent runs.
func (p *Policy) governsAgent() bool {
	for _, name := range []string{"model", "effort", "skipPermissions", "hookSet", "signIn"} {
		names := []string{"run", "agent", name}
		if _, limited := p.limits.find(names); limited || p.force.under(names...).kind != Absent {
			return true
		}
	}
	return false
}

const reasonAround = "the policy decides how the agent runs, and this could go around it"

// wayAround gives the limit for the arguments and the variables that could tell the agent something
// else than the policy does.
func (p *Policy) wayAround(names []string) (Limit, bool) {
	if len(names) != 3 || names[0] != "run" {
		return Limit{}, false
	}
	if names[1] == "agent" && names[2] == "args" {
		if limit, ok := p.limits.find(names); ok {
			return limit, true
		}
		return Limit{names: names, form: formPatterns, reason: reasonAround}, true
	}
	if names[1] == "env" {
		for _, prefix := range []string{"ANTHROPIC_", "CLAUDE_", "CODEX_", "OPENAI_"} {
			if strings.HasPrefix(names[2], prefix) {
				return Limit{names: names, form: formValues, reason: reasonAround}, true
			}
		}
	}
	return Limit{}, false
}

// RefusedArguments gives the arguments of a run flag that the policy does not allow. They are held to
// the same list as run.agent.args.
func (p *Policy) RefusedArguments(arguments []string) []string {
	if !p.answers() {
		return slices.Clone(arguments)
	}
	if !p.governsAgent() {
		return nil
	}
	limit, _ := p.wayAround([]string{"run", "agent", "args"})
	return slices.DeleteFunc(slices.Clone(arguments), func(a string) bool { return limit.AllowsEntry(textOf(a)) })
}

// admitted gives the value without what is outside its limit, and false when nothing is left of it.
func (f *folder) admitted(v Value, level Level, names []string, path Path) (Value, bool) {
	limit, ok := f.limitAt(level, names, path)
	if !ok {
		return v, true
	}
	if limit.form != formPatterns || v.kind != List {
		if limit.form != formPatterns && limit.Allows(v) {
			return v, true
		}
		f.refuse(level, path, true, v.shown()+" is outside the limit of the policy; "+limit.String())
		if limit.form != formPatterns {
			f.limited = append(f.limited, limitedKey{names, limit})
		}
		return Value{}, false
	}
	var kept []Value
	for i, item := range v.items() {
		if limit.AllowsEntry(item) {
			kept = append(kept, item)
		} else {
			f.refuse(level, path.Index(i), true, item.shown()+" is outside the limit of the policy; "+limit.String())
		}
	}
	return listOf(kept).at(v.Line()), true
}

const (
	reasonOtherKind = "a value and a map cannot take each other's place"
	reasonForced    = "the policy forces a value of another kind here"
)

// addsUp is true for the lists whose entries of all levels hold together.
func addsUp(at spot) bool {
	key := at.key()
	if key == nil {
		return false
	}
	switch key.Path {
	case "run.network.allow", "run.network.deny", "run.network.tlsPassthrough", "run.network.allowPrivate",
		"run.network.blockAddresses", "run.network.disable", "run.changes.protected", "run.security.exclude":
		return true
	}
	return false
}

// merge puts the members of a map of one level over what is there.
func (f *folder) merge(into *slot, tree Value, at spot, path Path, level Level) {
	for _, m := range tree.members() {
		below, path := at.step(m.Name), path.Key(m.Name)
		may := maySet(level, below, path)
		v := m.Value
		if key := below.key(); may && (key != nil || below.schema != nil && inRun(path)) {
			names, _ := path.names()
			var ok bool
			if v, ok = f.admitted(v, level, names, path); !ok {
				continue
			}
		}
		// An empty map sets no key, so every level may write one where the settings have a map.
		isSection := v.kind == Map && below.schema != nil && below.schema.kind == Map && (level != LevelProjectAgent || inRun(path))
		old := into.below[normal(m.Name)]
		if old != nil && level == LevelPolicy && clashes(old, v, below) {
			f.refuse(old.level, path, true, reasonForced)
			old = nil
			into.set(m.Name, &slot{level: level})
		}
		switch {
		case addsUp(below):
			f.mergeList(into, old, m.Name, v, below, path, level, may)
		case v.kind == Map && !v.empty():
			f.mergeMap(into, old, m.Name, v, below, path, level)
		case !may && !isSection:
			f.refuse(level, path, false, "the level "+string(level)+" may not set this key")
		case v.kind == Map:
			if old == nil {
				into.set(m.Name, &slot{level: level})
			} else if !old.isMap() {
				f.refuse(level, path, false, reasonOtherKind)
			}
		case below.is("run.profile") && !isProfile(v):
			f.refuse(level, path, false, v.shown()+" is no profile")
		case old != nil && old.isMap() && level != LevelPolicy:
			f.refuse(level, path, false, reasonOtherKind)
		default:
			if key := below.key(); level == LevelPolicy && key != nil && old != nil && (key.Merge == MergeAdd || key.Merge == MergeCeiling) {
				v = joinedLists(old.leaf, v)
			}
			into.set(m.Name, &slot{level: level, leaf: v})
		}
	}
}

func isProfile(v Value) bool {
	name, ok := v.Text()
	_, known := profileOf(name)
	return ok && known
}

// clashes says whether the value of the policy has to take the place of one of another kind.
func clashes(old *slot, v Value, at spot) bool {
	if addsUp(at) {
		return !old.union
	}
	return old.isMap() != (v.kind == Map)
}

func (f *folder) mergeMap(into, old *slot, name string, v Value, at spot, path Path, level Level) {
	if level == LevelPolicy {
		old = into.below[normal(name)] // a clash made room already
	}
	switch {
	case old == nil:
		made := &slot{level: level}
		f.merge(made, v, at, path, level)
		if len(made.order) > 0 {
			into.set(name, made)
		}
	case !old.isMap():
		f.refuse(level, path, false, reasonOtherKind)
	default:
		f.merge(old, v, at, path, level)
	}
}

func (f *folder) mergeList(into, old *slot, name string, v Value, at spot, path Path, level Level, may bool) {
	switch {
	case !may:
		f.refuse(level, path, false, "the level "+string(level)+" may not set this key")
		return
	case v.kind != List:
		f.refuse(level, path, false, v.shown()+" is no list")
		return
	case old == nil:
		old = &slot{union: true}
		into.set(name, old)
	}
	old.level = level
	for _, item := range v.items() {
		old.add(item, level, at.is("run.network.allow"))
	}
}

// joinedLists puts the forced entries behind the ones of the lower levels.
func joinedLists(lower, forced Value) Value {
	if lower.kind != List || forced.kind != List {
		return forced
	}
	seen := map[string]bool{}
	for _, item := range lower.items() {
		seen[item.identity()] = true
	}
	items := lower.Items()
	for _, item := range forced.items() {
		if !seen[item.identity()] {
			items = append(items, item)
		}
	}
	return listOf(items).at(forced.Line())
}

// disable takes the network rules away that run.network.disable names. A forced rule and a rule of the
// agent stay.
func (f *folder) disable(agentRules []string) (dropped, kept []string) {
	at := func(names ...string) *slot {
		s := f.top
		for _, name := range names {
			if s = s.below[name]; s == nil {
				return &slot{}
			}
		}
		return s
	}
	own := map[string]bool{}
	for _, id := range agentRules {
		own[normal(id)] = true
	}
	rules := at("run", "network", "allow")
	gone := map[string]bool{}
	for _, e := range at("run", "network", "disable").entries {
		id, ok := e.value.Text()
		if !ok {
			continue
		}
		index, there := rules.byID[normal(id)]
		if own[normal(id)] || there && rules.entries[index].level == LevelPolicy {
			kept = append(kept, id)
		} else if there {
			gone[normal(id)] = true
		}
	}
	rules.entries = slices.DeleteFunc(rules.entries, func(e entry) bool {
		id, ok := e.value.Get("id").Text()
		if !ok || !gone[normal(id)] {
			return false
		}
		dropped = append(dropped, id)
		return true
	})
	return dropped, kept
}

// Unusable gives the values of the policy in the settings that no run of this version can start with: a
// preset that no level replaced, or the first value of a limit. The run does not start, and the paths
// name the key in the policy, such as defaults.run.guest.user.
func (f Folded) Unusable() []Fault {
	level := map[string]Level{}
	for _, s := range f.Sources {
		level[s.Path.String()] = s.Level
	}
	var found []Fault
	// The first value of a limit may be one that the key does not take at all.
	for _, fault := range settingsSchema.check(f.Tree, Path{}, unusable(f.Tree)) {
		key := Path{}
		from, known := level[""]
		for _, s := range fault.Path.steps() {
			next := Path{&step{before: key.last, name: s.name, index: s.index, kind: s.kind}}
			key = next
			if l, ok := level[key.String()]; ok {
				from, known = l, true
			}
		}
		if !known || from != LevelPolicyDefault {
			continue
		}
		section := KeyPath("defaults")
		names, plain := keyNames(fault.Path)
		if _, limited := f.policy.limits.find(names); plain && limited && f.policy.defaults.under(names...).kind == Absent {
			section = KeyPath("allow")
		}
		fault.Path = section.join(fault.Path)
		found = append(found, fault)
	}
	return found
}

// keyNames gives the names in front of the first place in a list.
func keyNames(path Path) ([]string, bool) {
	var names []string
	for _, s := range path.steps() {
		if s.kind != nameStep {
			break
		}
		names = append(names, s.name)
	}
	return names, len(names) > 0
}

// ForcedWithoutMeaning gives the forced keys that mean nothing in the place, sorted (contract, section
// 7). The fold keeps their values; the place reports them, so that nobody takes them for enforced.
func (p *Policy) ForcedWithoutMeaning(place Place) []Path {
	var found []Path
	for _, w := range p.forcedKeys() {
		if key := spotAt(w.names).key(); !key.AppliesIn(place) {
			found = append(found, KeyPath(w.names...))
		}
	}
	slices.SortFunc(found, func(a, b Path) int { return strings.Compare(a.String(), b.String()) })
	return found
}

func (p *Policy) forcedKeys() []written {
	m := meaning{}
	return m.keys(p.Force(), "force")
}
