package policy

import (
	"crypto/sha512"
	"encoding/hex"
	"fmt"
	"slices"
	"strconv"
	"strings"
)

// Policy is a valid policy, or [NoPolicy]. It does not change after it was made, and any number of
// goroutines may use one. Only [Read] and NoPolicy make one: a nil Policy and the zero Policy say that
// something went wrong, and every method then gives the answer that opens nothing.
type Policy struct {
	// table is nil for a policy of no place.
	table    *Table
	state    state
	id       string
	version  int64
	digest   string
	force    Value
	defaults Value
	limits   limits
	warnings []Fault
	// layers has the policies that Merge made this one of.
	layers []Layer
	// leftOut has the keys of a merged policy whose presets were all outside a limit. The fold gives
	// each the first allowed value when no level gave it one.
	leftOut [][]string
	closed  []Conflict
}

type state uint8

const (
	unread state = iota
	none
	valid
)

// NoPolicy is the answer for a place without a policy. A file that exists and cannot be read is not
// that: it stops every new run.
func NoPolicy() *Policy { return &Policy{state: none, force: mapOf(), defaults: mapOf()} }

// usable is false for a Policy that nothing made.
func (p *Policy) usable() bool { return p != nil && p.state != unread }

// answers is true for a policy that the fold and the gate can ask: one of Aviary.
func (p *Policy) answers() bool { return p.usable() && p.table.ours() }

// Kind is the kind of the document, and empty for [NoPolicy].
func (p *Policy) Kind() string {
	if p == nil || p.table == nil {
		return ""
	}
	return p.table.kind
}

// Exists says whether there is a policy. It is false for [NoPolicy], and true for a nil Policy, which
// stands for a policy nobody could read.
func (p *Policy) Exists() bool { return p == nil || p.state != none }

// ID is the name of the policy.
func (p *Policy) ID() string {
	if p == nil {
		return ""
	}
	return p.id
}

// Version rises with each change of the policy.
func (p *Policy) Version() int64 {
	if p == nil {
		return 0
	}
	return p.version
}

// SHA384 is the digest of the exact bytes of the file, in lower case hexadecimal digits.
func (p *Policy) SHA384() string {
	if p == nil {
		return ""
	}
	return p.digest
}

// Force gives the section force, an empty map when it is not written.
func (p *Policy) Force() Value {
	if p == nil {
		return Value{}
	}
	return p.force
}

// Defaults gives the section defaults, an empty map when it is not written.
func (p *Policy) Defaults() Value {
	if p == nil {
		return Value{}
	}
	return p.defaults
}

// Limits gives the members of allow in the order of the file.
func (p *Policy) Limits() []Limit {
	if p == nil {
		return nil
	}
	return slices.Clone(p.limits.list)
}

// Warnings names the values that have no effect, or that only stop a run that uses them. The policy is
// in force all the same.
func (p *Policy) Warnings() []Fault {
	if p == nil {
		return nil
	}
	return slices.Clone(p.warnings)
}

// Closed names the keys on which the policies of a merge disagreed and which hold their strictest value for it: see
// [MergeOptions]. It is for the person, who sees a closed key that no single policy closes.
func (p *Policy) Closed() []Conflict {
	if p == nil {
		return nil
	}
	return slices.Clone(p.closed)
}

// Read reads the bytes of a policy file. A file with a fault gives an [InvalidError] with every fault
// of the first step that found one, and no policy.
func Read(file []byte) (*Policy, error) { return aviary.Read(file) }

// Read is the function [Read] for the documents of this kind. A document of another kind is refused.
func (t *Table) Read(file []byte) (*Policy, error) {
	root, err := readYAML(file)
	if err != nil {
		return nil, err
	}
	if err := invalid(StepSchema, t.checkForm(root)); err != nil {
		return nil, err
	}
	digest := sha512.Sum384(file)
	p := &Policy{table: t, state: valid, digest: hex.EncodeToString(digest[:]), force: mapOf(), defaults: mapOf()}
	p.id, _ = root.Get("id").Text()
	version, _ := root.Get("version").Number()
	p.version = int64(version)
	if force := root.Get("force"); force.kind == Map {
		p.force = force
	}
	if defaults := root.Get("defaults"); defaults.kind == Map {
		p.defaults = defaults
	}
	m := meaning{table: t, policy: p}
	m.check(root.Get("allow"))
	if err := invalid(StepMeaning, m.faults); err != nil {
		return nil, err
	}
	p.warnings = m.warnings
	return p, nil
}

// ReadSettings reads the values of a level: a settings file, or the values of one run as YAML or JSON.
// Only the step yaml is made. The error is an [InvalidError].
func ReadSettings(file []byte) (Value, error) { return readYAML(file) }

// checkForm is the step schema.
func (t *Table) checkForm(root Value) []Fault {
	if root.kind != Map {
		return []Fault{{Line: root.Line(), Reason: "the file is " + root.kind.name() + "; a policy is a map"}}
	}
	// The two sections share one part of the schema, so they are checked beside the rest.
	rest := mapOf()
	var faults []Fault
	for _, m := range root.members() {
		if name := m.Name; name == "force" || name == "defaults" {
			faults = t.settings.check(m.Value, KeyPath(name), faults)
		} else {
			rest.inner.members = append(rest.inner.members, m)
		}
	}
	faults = t.form.check(rest.at(root.Line()), Path{}, faults)
	if number, ok := root.Get("schema").Number(); ok && number == 0 {
		faults = append(faults, Fault{Path: KeyPath("schema"), Line: root.Get("schema").Line(), Reason: "0 is not 1, the schema this version reads"})
	}
	return faults
}

// meaning is the third step (contract, section 2). The numbers in the comments are those of its rules.
type meaning struct {
	table    *Table
	policy   *Policy
	faults   []Fault
	warnings []Fault
}

func (m *meaning) fault(path Path, line int, reason string) {
	m.faults = append(m.faults, Fault{Path: path, Line: line, Reason: reason})
}

func (m *meaning) warn(path Path, line int, reason string) {
	m.warnings = append(m.warnings, Fault{Path: path, Line: line, Reason: reason})
}

// written is a key of the class policy in a section, with its value.
type written struct {
	names []string
	path  Path
	table string
	key   *Key
	value Value
}

func (m *meaning) check(allow Value) {
	forced := m.keys(m.policy.force, "force")
	preset := m.keys(m.policy.defaults, "defaults")
	m.allow(allow, forced, preset)
	m.presets(preset)
	if !m.table.ours() {
		return
	}
	for _, f := range unusableBuild(m.policy.force) {
		m.fault(KeyPath("force").join(f.Path), f.Line, f.Reason)
	}
	for _, f := range unusableBuild(m.policy.defaults) {
		m.warn(KeyPath("defaults").join(f.Path), f.Line, f.Reason+"; a build that uses this preset does not start")
	}
	for _, f := range unusable(m.policy.force) {
		m.fault(KeyPath("force").join(f.Path), f.Line, f.Reason)
	}
	for _, f := range unusable(m.policy.defaults) {
		m.warn(KeyPath("defaults").join(f.Path), f.Line, f.Reason+"; a run that uses this preset does not start")
	}
	for _, f := range withoutEffect(m.policy.force) {
		m.warn(KeyPath("force").join(f.Path), f.Line, f.Reason)
	}
	for _, f := range withoutEffect(m.policy.defaults) {
		m.warn(KeyPath("defaults").join(f.Path), f.Line, f.Reason)
	}
}

func (p Path) join(q Path) Path {
	for _, s := range q.steps() {
		p = Path{&step{before: p.last, name: s.name, index: s.index, kind: s.kind}}
	}
	return p
}

const (
	reasonPreference = "this is the person's own setting, and a policy may not name it"
	reasonNoKey      = "this is no key a policy may name"
)

// keys gives the keys that a section names (rules 1 and 2).
func (m *meaning) keys(section Value, name string) []written {
	var found []written
	var walk func(v Value, at spot, names []string, path Path)
	walk = func(v Value, at spot, names []string, path Path) {
		for _, member := range v.members() {
			below, path := at.step(member.Name), path.Key(member.Name)
			names := append(slices.Clip(names), member.Name)
			key := below.key()
			switch {
			case key != nil && key.Class == ClassPolicy:
				found = append(found, written{names: names, path: path, table: key.Path, key: key, value: member.Value})
			case key != nil:
				m.fault(path, member.Value.Line(), reasonPreference)
			case len(member.Value.members()) > 0:
				walk(member.Value, below, names, path)
			default:
				m.fault(path, member.Value.Line(), reasonNoKey+"; it sets no key")
			}
		}
	}
	walk(section, m.table.root(), nil, KeyPath(name))
	return found
}

// allow reads the limits (rules 3, 4, 5 and 8).
func (m *meaning) allow(allow Value, forced, preset []written) {
	exact, tables := map[string]bool{}, map[string]bool{}
	for _, w := range forced {
		exact[joined(w.names)], tables[w.table] = true, true
	}
	for _, member := range allow.members() {
		path, line := KeyPath("allow").limit(member.Name), member.Value.Line()
		names := strings.Split(member.Name, ".")
		at := m.table.at(names)
		key := at.key()
		switch {
		case slices.Contains(names, ""):
			m.fault(path, line, quoted(member.Name)+" is no key path; write the steps between dots")
			continue
		case key == nil:
			m.fault(path, line, reasonNoKey)
			continue
		case key.Class != ClassPolicy:
			m.fault(path, line, reasonPreference)
			continue
		// A * can stand only where the table has one, so the row of the table tells the keys it equals.
		case exact[joined(names)] || slices.Contains(names, "*") && tables[key.Path]:
			m.fault(path, line, "the key is in force and in allow; it may be in one of them")
			continue
		}
		if limit, ok := m.form(names, member.Value, path, at); ok {
			limit.line = line
			if m.values(limit, path, at) && !slices.ContainsFunc(preset, func(w written) bool {
				return w.table == key.Path && (joined(w.names) == joined(names) || slices.Contains(names, "*"))
			}) {
				m.loosens(limit, path, *key)
			}
			m.policy.limits.add(limit)
		}
	}
}

// form reads one of the three forms of a limit (rule 5).
func (m *meaning) form(names []string, v Value, path Path, at spot) (Limit, bool) {
	fail := func(at Path, line int, reason string) (Limit, bool) {
		m.fault(at, line, reason)
		return Limit{}, false
	}
	line, key := v.Line(), at.key()
	switch members := v.members(); {
	case v.kind == List && m.table.takesPatterns(key):
		return m.patterns(names, v, path)
	case v.kind == List && at.schema.kind == List:
		return fail(path, line, "this list takes no limit")
	case v.kind == List:
		plain := func(v Value) bool { return v.kind == Bool || v.kind == Number || v.kind == Text }
		if len(v.items()) == 0 {
			return fail(path, line, "an empty list of values; write at least one")
		}
		for _, item := range v.items() {
			if !plain(item) {
				return fail(path, item.Line(), item.shown()+" among the values; only texts, numbers, true and false are allowed")
			}
		}
		return valueLimit(names, v.items()), true
	case len(members) == 1 && (members[0].Name == "hosts" || members[0].Name == "paths" || members[0].Name == "names"):
		if !m.table.takesPatterns(key) {
			return fail(path, line, "this key takes no patterns; it is no list that a limit can judge")
		}
		if members[0].Value.kind != List {
			return fail(path, line, "the patterns are "+members[0].Value.kind.name()+"; write a list of texts")
		}
		return m.patterns(names, members[0].Value, path)
	case len(members) > 0 && !slices.ContainsFunc(members, func(m Member) bool { return m.Name != "min" && m.Name != "max" }):
		if !key.Number {
			return fail(path, line, "this key takes no range; it holds no number")
		}
		ends := [2]*float64{}
		fine := true
		for i, name := range [2]string{"min", "max"} {
			end := v.Get(name)
			if end.kind == Absent {
				continue
			}
			number, isNumber := end.Number()
			if !isNumber {
				_, fine = fail(path.Key(name), end.Line(), end.shown()+" is no number")
			}
			ends[i] = &number
		}
		if fine && ends[0] != nil && ends[1] != nil && *ends[0] > *ends[1] {
			return fail(path, line, "min is above max")
		}
		return rangeLimit(names, ends[0], ends[1]), fine
	}
	return fail(path, line, "this is no limit; write a list of values, a range with min and max, or for a list its patterns")
}

func (m *meaning) patterns(names []string, list Value, path Path) (Limit, bool) {
	var patterns []string
	for _, item := range list.items() {
		if item.kind != Text || item.text == "" {
			m.fault(path, item.Line(), item.shown()+" is no pattern; a pattern is a text that is not empty")
			return Limit{}, false
		}
		patterns = append(patterns, item.text)
	}
	return patternLimit(names, patterns, m.table.hosts(names)), true
}

// values holds the values of a limit against what the key takes (rule 8). Of a range only the end that
// a refused key falls back to is looked at. It is true when the key takes all of them.
func (m *meaning) values(limit Limit, path Path, at spot) bool {
	asked := limit.values
	if first, ok := limit.first(); ok && limit.form == formRange {
		asked = []Value{first.at(limit.line)}
	}
	taken := true
	for _, v := range asked {
		if faults := at.schema.check(v, path, nil); len(faults) > 0 {
			m.warnings = append(m.warnings, faults[0])
			taken = false
		}
	}
	if !taken || !m.table.ours() || limit.form != formValues || slices.Contains(limit.names, "*") {
		return taken
	}
	// Each value fits the key. It can still be that this version runs with none of them.
	for _, v := range asked {
		if len(unusable(withValue(Value{}, limit.names, v, limit))) == 0 {
			return true
		}
	}
	m.warn(path, limit.line, "no run of this version can start with a value of this limit")
	return true
}

// loosens warns when a value that is stricter than the whole limit, or than a part of it, gives way to a looser one:
// the built-in value, or the first allowed one when the built-in value is outside. The caller has looked that no
// preset stands in.
func (m *meaning) loosens(limit Limit, path Path, key Key) {
	instead, ok := limit.first()
	if !ok {
		return
	}
	end, out := "", "; set the value that shall stand in under defaults"
	switch {
	case limit.Allows(key.Unwritten):
		instead, end = key.Unwritten, ", the built-in value"
	case limit.form == formValues:
		out += ", or write the strictest value first"
	case limit.min != nil:
		end = ", its min"
	default:
		end = ", its max"
	}
	tighter := func(v Value) bool {
		strict, ok := key.Stricter(v, instead)
		return ok && strict.Equal(v) && !v.Equal(instead)
	}
	inside, outside := slices.ContainsFunc(limit.values, tighter), key.Order == OrderLower || key.Order == OrderHigher
	if limit.form == formRange {
		bound := limit.min
		if key.Order == OrderHigher {
			bound = limit.max
		}
		inside = bound != nil && tighter(numberOf(*bound))
	}
	for _, chain := range key.Chains {
		outside = outside || slices.ContainsFunc(chain, func(v Value) bool { return !limit.Allows(v) && tighter(v) })
	}
	if inside && outside {
		m.warn(path, limit.line, "a stricter value outside this limit gives way to "+instead.shown()+end+", which is looser"+out)
	}
}

// presets holds the values of defaults against their limits (rule 6).
func (m *meaning) presets(preset []written) {
	for _, w := range preset {
		limit, ok := m.policy.limits.find(w.names)
		if !ok {
			continue
		}
		if limit.form != formPatterns {
			if !limit.Allows(w.value) {
				m.fault(w.path, w.value.Line(), w.value.shown()+" is outside the limit in allow; "+limit.String())
			}
			continue
		}
		for _, entry := range w.value.items() {
			if !limit.AllowsEntry(entry) {
				m.fault(w.path, entry.Line(), entry.shown()+" is outside the limit in allow; "+limit.String())
			}
		}
	}
}

func atMost(have, most int, what string) string {
	return fmt.Sprintf("%d %s; at most %s are allowed", have, what, strconv.Itoa(most))
}
