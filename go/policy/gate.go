package policy

import (
	"path"
	"slices"
	"strings"
)

// Refusal is the answer of the gate to a change that the policy does not allow. Nothing may change.
type Refusal struct {
	// Policy and Version name the policy. A merged one gives its names together, and no version.
	Policy  string
	Version int64
	// Path is the key that the policy decides. It is empty when the question named none.
	Path   Path
	Reason string
}

func (r *Refusal) Error() string {
	key := r.Path.String()
	if key == "" {
		key = "this"
	}
	return "the policy " + quoted(r.Policy) + " does not allow " + key + ": " + r.Reason
}

func (p *Policy) refusal(at Path, reason string) error {
	return &Refusal{Policy: p.id, Version: p.version, Path: at, Reason: reason}
}

// The gate (contract, section 6). A living run asks the policy it started under, everything else the
// one in force now. Each question gives nil when the change may be made, else a [Refusal], or
// [ErrNoAnswer] from a Policy that was not read.
//
// The gate judges the key that is set. It does not judge what a profile then sets, so a program folds
// again after a change and uses only what the fold gives.

// MaySet asks whether a key may get the value. An absent value takes the key out, which is always
// allowed. A map is judged with every key in it.
func (p *Policy) MaySet(key Path, v Value) error {
	if !p.answers() {
		return ErrNoAnswer
	}
	if p.state == none || v.kind == Absent {
		return nil
	}
	names, plain := key.names()
	if !plain {
		return p.refusal(key, "a list is set as a whole")
	}
	return p.judge(names, key, v)
}

// MayWrite asks whether a settings file with these values may be written. The section run of an agent
// is judged as run too.
func (p *Policy) MayWrite(settings Value) error {
	if err := p.MaySet(Path{}, settings); err != nil {
		return err
	}
	for _, agent := range settings.Get("agents").members() {
		if err := p.MaySet(KeyPath("run"), agent.Value.Get("run")); err != nil {
			return err
		}
	}
	return nil
}

const reasonForce = "the policy forces its own value"

func (p *Policy) judge(names []string, at Path, v Value) error {
	forced, isForced := p.forced(names)
	key := spotAt(names).key()
	adds := key != nil && (key.Merge == MergeAdd || key.Merge == MergeCeiling)
	// The members of two maps are judged one by one.
	if isForced && !adds && !(forced.kind == Map && v.kind == Map) && !forced.Equal(v) {
		return p.refusal(at, v.shown()+" is not "+forced.shown()+"; "+reasonForce)
	}
	limit, limited := p.limits.find(names)
	// Whether the gate holds the arguments and variables of the agent to the rule of the
	// fold. It does, or a living run could take a way around.
	if around, ok := p.wayAround(names); ok && p.governsAgent() {
		limit, limited = around, true
	}
	switch {
	case !limited:
	case limit.form == formPatterns && v.kind == List:
		for i, entry := range v.items() {
			if !limit.AllowsEntry(entry) {
				return p.refusal(at.Index(i), entry.shown()+" is outside the limit; "+limit.String())
			}
		}
	case !limit.Allows(v):
		return p.refusal(at, v.shown()+" is outside the limit; "+limit.String())
	}
	if v.kind != Map {
		if p.decidesBelow(names) {
			return p.refusal(at, "the policy decides a key below it, and "+v.shown()+" leaves no place for that key")
		}
		return nil
	}
	for _, m := range v.members() {
		if err := p.judge(append(slices.Clip(names), m.Name), at.Key(m.Name), m.Value); err != nil {
			return err
		}
	}
	return nil
}

// decidesBelow says whether the policy forces or limits a key below the one of these names.
func (p *Policy) decidesBelow(names []string) bool {
	if !p.force.under(names...).empty() && p.force.under(names...).kind == Map {
		return true
	}
	name, _ := p.force.under("run", "profile").Text()
	if given, known := profileOf(name); known && given.settings(0).under(names...).kind == Map {
		return true
	}
	return slices.ContainsFunc(p.limits.list, func(l Limit) bool {
		return len(l.names) > len(names) && overlap(l.names[:len(names)], names)
	})
}

// MayAddRule asks whether a network rule for the host may be added.
func (p *Policy) MayAddRule(host string) error {
	if !p.answers() {
		return ErrNoAnswer
	}
	if mode, ok := p.forced([]string{"run", "network", "mode"}); ok && mode.isText("blocked") {
		return p.refusal(KeyPath("run", "network", "mode"), "the policy forces a run without a network")
	}
	return p.entryInside(KeyPath("run", "network", "allow"), textOf(host))
}

func (p *Policy) entryInside(list Path, entry Value) error {
	names, _ := list.names()
	limit, limited := p.limits.find(names)
	if around, ok := p.wayAround(names); ok && p.governsAgent() {
		limit, limited = around, true
	}
	if limited && !limit.AllowsEntry(entry) {
		return p.refusal(list, entry.shown()+" is outside the limit; "+limit.String())
	}
	return nil
}

// MayRemoveRule asks whether the network rule of that id may be taken away.
func (p *Policy) MayRemoveRule(id string) error {
	if !p.answers() {
		return ErrNoAnswer
	}
	for _, rule := range p.force.under("run", "network", "allow").items() {
		if own, ok := rule.Get("id").Text(); ok && sameText(own, id) {
			return p.refusal(KeyPath("run", "network", "allow"), "the policy forces the rule "+quoted(id))
		}
	}
	return nil
}

// MayAddEntry asks whether a list may get one more entry.
func (p *Policy) MayAddEntry(list Path, entry Value) error {
	if !p.answers() {
		return ErrNoAnswer
	}
	if p.state == none {
		return nil
	}
	names, plain := list.names()
	if !plain {
		return p.refusal(list, "this is no list with a name")
	}
	if _, isForced := p.forced(names); isForced {
		if key := spotAt(names).key(); key == nil || key.Merge != MergeAdd && key.Merge != MergeCeiling {
			return p.refusal(list, reasonForce)
		}
	}
	return p.entryInside(list, entry)
}

// MayWriteFile asks whether a file may be written. Aviary never writes the file of a policy, with a
// policy or without one. The caller follows the links in target first; a link elsewhere with the same
// name is refused here.
func MayWriteFile(target string, policyFiles []string) error {
	name := func(file string) string { return lower(normal(path.Base(path.Clean(file)))) }
	for _, file := range policyFiles {
		if strings.EqualFold(name(file), name(target)) {
			return &Refusal{Reason: "this is the file of a policy, and Aviary only reads it"}
		}
	}
	return nil
}

// FeatureOn says whether the feature of that name may be used. settings is the outcome of the fold; an
// absent value leaves it out of the question.
func (p *Policy) FeatureOn(name string, settings Value) bool {
	if !p.answers() {
		return false
	}
	names := []string{"features", name}
	if v, ok := p.forced(names); ok && !v.isBool(true) {
		return false
	}
	if limit, ok := p.limits.find(names); ok && !limit.Allows(boolOf(true)) {
		return false
	}
	set := settings.under(names...)
	return set.kind == Absent || set.isBool(true)
}

// AccessKind says whether an access request of the kind may be put to a person.
func (p *Policy) AccessKind(kind string, settings Value) bool {
	return p.listed("kinds", kind, settings)
}

// AccessAnswers gives the answers that a person may give to an access request. The answer deny is
// always there.
func (p *Policy) AccessAnswers(settings Value) []string {
	answers := []string{"deny"}
	for _, answer := range []string{"once", "project", "session"} {
		if p.listed("answers", answer, settings) {
			answers = append(answers, answer)
		}
	}
	return answers
}

func (p *Policy) listed(list, entry string, settings Value) bool {
	if !p.answers() {
		return false
	}
	names := []string{"access", list}
	have := settings.under(names...)
	if have.kind == Absent {
		have = p.force.under(names...)
	}
	if have.kind != Absent && !slices.ContainsFunc(have.items(), func(v Value) bool { return v.Equal(textOf(entry)) }) {
		return false
	}
	limit, limited := p.limits.find(names)
	return !limited || limit.AllowsEntry(textOf(entry))
}

// Offered gives the values that a person can choose for the key.
func (p *Policy) Offered(key Path, values []Value) []Value {
	return slices.DeleteFunc(slices.Clone(values), func(v Value) bool { return p.MaySet(key, v) != nil })
}
