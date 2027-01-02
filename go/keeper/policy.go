package keeper

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/policy"
	"github.com/iRavenIO/aviary/go/run"
)

// The keys of the policy contract that this keeper carries out.
const (
	keyMinutes = "run.maxMinutes"
	keyCalls   = "run.maxModelCalls"
	keyMode    = "run.network.mode"
	keyAllow   = "run.network.allow"
	keyDeny    = "run.network.deny"
	keyBlock   = "run.network.blockAddresses"
	keyCountry = "run.network.blockCountries"
	keyCPUs    = "run.vm.cpus" // the operator has given the machine its size already
	keyMemory  = "run.vm.memory"

	keyAnswerWait = "access.answerTimeoutSeconds"
	keyAnswers    = "access.answers"
	keyKinds      = "access.kinds"
)

const (
	defaultMinutes = 60 // of a run that names no limit
	beatSeconds    = 60 // run.DefaultLimits
)

// asIs are the other keys that hold here, each with the one value that this keeper behaves by. nil: every value holds,
// because the key asks for nothing that this place does. A key in neither list is refused, whoever set it, so that no
// rule is dropped in silence.
var asIs = map[string]any{
	keyAnswerWait:                           nil, // see askRulesOf
	keyAnswers:                              nil,
	keyKinds:                                nil,
	"failClosed":                            true, // the run is cut off when the core takes no records
	"log.sealPolicy":                        "hybrid",
	keyAgentImport:                          false, // nothing of a Mac is here to import
	"run.changes.apply":                     "manual",
	"run.changes.limits.maxBytes":           nil, // no version of Aviary reads these four
	"run.changes.limits.maxDeletionPercent": nil,
	"run.changes.limits.maxDeletions":       nil,
	"run.changes.limits.maxFiles":           nil,
	"run.changes.protected":                 []any{},
	"run.changes.protectedDefaults":         true, // nothing is put into a folder of a person here
	"run.changes.review":                    "run-end",
	"run.env":                               map[string]any{},
	"run.filesystem.direct.snapshot":        true, // the Mac keeps what was there, see livefolder.go
	"run.filesystem.mode":                   "isolated",
	"run.guest.user":                        "agent",
	"run.network.allowPrivate":              []any{},
	"run.network.disable":                   nil, // the fold has taken the rules away
	"run.network.quic":                      false,
	"run.network.recordBodies":              false,
	"run.network.registry.cooldownDays":     0,
	"run.network.registry.installScripts":   true,
	"run.network.tlsPassthrough":            []any{},
	"run.profile":                           nil, // the four keys that it sets are looked at
	"run.security.exclude":                  []any{},
	"security.terminalFilter":               true,
}

// settings is run.Policy: it folds the policy of the cluster and the one of the client over what the request asks for.
type settings struct {
	most      int                 // the longest run of this place in minutes
	root      bool                // the ClusterPolicy grants root to this run
	cluster   *run.PolicyDocument // of the ClusterPolicy
	agent     *agent              // nil: a plain command
	countries Countries
	level     func() error              // whether the run may have its level where it is. nil: yes
	began     func(run.Terms, askRules) // gets what the run starts with
}

// Fold implements run.Policy.
func (s settings) Fold(_ context.Context, r run.Request) (run.Terms, error) {
	t, q, err := s.fold(r, false)
	if err == nil && s.began != nil {
		s.began(t, q)
	}
	return t, err
}

// fold does it for a run that starts, or for one that is going and gets other network rules. In the second case the agent
// has its settings, the clone is over, and a secret whose host is closed goes nowhere.
func (s settings) fold(r run.Request, live bool) (run.Terms, askRules, error) {
	if s.level != nil {
		if err := s.level(); err != nil {
			return run.Terms{}, askRules{}, err
		}
	}
	p, refs, err := s.layers(r.Policy)
	if err != nil {
		return run.Terms{}, askRules{}, err
	}
	levels, err := asked(r.Settings)
	if err != nil {
		return run.Terms{}, askRules{}, err
	}
	minutes := min(defaultMinutes, s.most)
	if r.Line != nil {
		minutes = s.most // it can wait for a Mac that sleeps, and its time runs on meanwhile
	}
	base, err := tree(map[string]any{keyMinutes: minutes, keyMode: pod.ModeAllowlist})
	if err != nil {
		return run.Terms{}, askRules{}, err
	}
	folded, err := policy.Fold(p, policy.Input{Levels: append(levels, policy.Settings{Level: policy.LevelDefault, Tree: base})})
	if err != nil {
		return run.Terms{}, askRules{}, err
	}
	for _, f := range folded.Refused {
		switch {
		case f.Level == policy.LevelDefault || f.Level == policy.LevelPolicyDefault:
		case f.ByPolicy:
			return run.Terms{}, askRules{}, forbidden(p, f.Path.String(), "A policy does not allow this value.")
		default:
			return run.Terms{}, askRules{}, notHere(f.Path.String(), "the setting does not fit beside the others")
		}
	}
	bad := folded.Unusable()
	if s.root { // root is what this version of the contract lacks, and this place gives it at the level vm
		bad = slices.DeleteFunc(bad, func(f policy.Fault) bool { return f.Path.String() == keyUser })
	}
	if len(bad) > 0 {
		return run.Terms{}, askRules{}, forbidden(p, bad[0].Path.String(), "The policy gives a value that no run can start with.")
	}
	c := carrier{copies: r.Line != nil && slices.Contains(r.Line.Channels, string(line.Files)), root: s.root, command: r.Program.Kind == run.KindCommand, most: s.most, there: map[string]bool{}, natural: s.agent.natural(), asked: r.Settings, out: map[string]any{}, raw: map[string]policy.Value{}}
	if err := c.walk(folded.Tree, nil); err != nil {
		return run.Terms{}, askRules{}, err
	}
	if err := c.limits(p); err != nil {
		return run.Terms{}, askRules{}, err
	}
	if in := r.Inputs; in != nil && in.Files != nil && in.Files.Kind == run.KindGit && c.out[keyMode] == pod.ModeBlocked && !live {
		return run.Terms{}, askRules{}, refused("inputs.files", "A clone needs the network, and this run has none.")
	}
	if err := s.agent.reach(c.out, p); err != nil {
		return run.Terms{}, askRules{}, err
	}
	t := run.Terms{MaxMinutes: &c.minutes, MostMinutes: &s.most, MaxModelCalls: c.calls, Policies: refs, Settings: c.out}
	for _, k := range p.ForcedWithoutMeaning(policy.Cluster) {
		t.Unheld = append(t.Unheld, k.String())
	}
	if s.agent != nil && !live {
		if err := s.agent.take(c.out, p); err != nil {
			return run.Terms{}, askRules{}, err
		}
	}
	t.Extend = func(minutes int) error {
		v, err := tree(map[string]any{keyMinutes: minutes})
		if err != nil {
			return err
		}
		if p.MaySet(policy.KeyPath("run", "maxMinutes"), v.Get("run").Get("maxMinutes")) != nil {
			return forbidden(p, keyMinutes, "The policy does not allow this limit.")
		}
		return nil
	}
	// A list that the helpers would refuse fails here, where the answer can say so.
	codes, _ := c.out[keyCountry].([]string)
	abroad, err := s.countries.of(codes)
	if err != nil {
		return run.Terms{}, askRules{}, notHere(keyCountry, err.Error())
	}
	named, _ := c.out[keyBlock].([]netip.Prefix)
	if n := len(blockSpans(named, abroad)); n > pod.MaxBlockRanges {
		return run.Terms{}, askRules{}, notHere(keyCountry, fmt.Sprintf("the blocked countries make %d ranges, and %d are the most", n, pod.MaxBlockRanges))
	}
	start, err := startMessage(t)
	if err != nil {
		return run.Terms{}, askRules{}, err
	}
	if live {
		return t, askRules{}, nil
	}
	// And so does a secret that cannot be carried out: nothing has started yet.
	if _, err := planOf(r.Secrets, s.agent.tails(), start.Mode, start.Policy.Rules, start.Policy.Deny); err != nil {
		return run.Terms{}, askRules{}, err
	}
	if err := cloneBesideSecret(r); err != nil {
		return run.Terms{}, askRules{}, err
	}
	return t, askRulesOf(p, c.raw), nil
}

// layers reads the documents and makes one policy of them. A document that cannot be read is never none.
func (s settings) layers(sent *run.PolicyDocument) (*policy.Policy, []run.PolicyRef, error) {
	var all []policy.Layer
	for _, l := range []struct {
		source string
		doc    *run.PolicyDocument
		sent   bool
	}{{"cluster", s.cluster, false}, {"client", sent, true}} {
		if l.doc == nil {
			continue
		}
		bad := func(why string) error {
			return &run.Error{Code: run.PolicyRefused, Message: "The policy of the " + l.source + " cannot be used, so the run does not start.", Details: map[string]any{"policy": l.source, "reason": why}}
		}
		if run.DigestOf([]byte(l.doc.Document)) != l.doc.SHA384 {
			return nil, nil, bad("It does not have the declared digest.")
		}
		p, err := policy.Read([]byte(l.doc.Document))
		if err != nil {
			return nil, nil, bad(short(err.Error()))
		}
		all = append(all, policy.Layer{Source: l.source, Policy: p, Sent: l.sent})
	}
	p, err := policy.MergeLayers(all...)
	if c := (*policy.ConflictError)(nil); errors.As(err, &c) {
		first := c.Conflicts[0]
		return nil, nil, &run.Error{Code: run.PolicyConflict, Message: short("Two policies contradict each other: " + err.Error()), Details: map[string]any{
			"key": first.Path.String(), "policies": []string{first.Between[0].Policy.ID(), first.Between[1].Policy.ID()},
		}}
	}
	if err != nil {
		return nil, nil, err
	}
	var refs []run.PolicyRef
	for _, l := range p.Layers() {
		refs = append(refs, run.PolicyRef{ID: l.Policy.ID(), Version: l.Policy.Version(), Source: l.Source, SHA384: "sha384:" + l.Policy.SHA384()})
	}
	return p, refs, nil
}

func short(text string) string {
	const most = 500
	if len(text) > most {
		text = strings.ToValidUTF8(text[:most], "") + "..."
	}
	return text
}

func forbidden(p *policy.Policy, key, message string) error {
	return &run.Error{Code: run.PolicyRefused, Message: message, Details: map[string]any{"key": key, "policy": p.ID()}}
}

func notHere(key, why string) error { return refused("settings", key+": "+why+".") }

// asked puts the settings of a request on the levels that may set them. The contract gives a run its own level, and
// some keys only to a project or to all runs; the caller speaks for each of them here, below the policies.
func asked(set map[string]any) ([]policy.Settings, error) {
	parts := map[policy.Level]map[string]any{}
	for key, v := range set {
		k, there := keyOf(strings.Split(key, "."))
		switch {
		case !there || k.Class != policy.ClassPolicy || !k.AppliesIn(policy.Cluster):
			return nil, notHere(key, "the key has no meaning in a run on a cluster")
		case key == keyAllow:
			rules, err := rulesOf(v)
			if err != nil {
				return nil, err
			}
			v = rules
		}
		level := policy.Level("")
		for _, l := range []struct {
			letter string
			level  policy.Level
		}{{"R", policy.LevelRun}, {"P", policy.LevelProject}, {"A", policy.LevelAgent}, {"G", policy.LevelGlobal}} {
			if level == "" && strings.Contains(k.Levels, l.letter) {
				level = l.level
			}
		}
		if level == "" {
			return nil, notHere(key, "only a policy sets this key")
		}
		if parts[level] == nil {
			parts[level] = map[string]any{}
		}
		parts[level][key] = v
	}
	var all []policy.Settings
	for level, part := range parts {
		t, err := tree(part)
		if err != nil {
			return nil, err
		}
		all = append(all, policy.Settings{Level: level, Tree: t})
	}
	return all, nil
}

// keyOf finds the row of the key table.
func keyOf(names []string) (policy.Key, bool) {
	for _, k := range keyTable {
		steps := strings.Split(k.Path, ".")
		if len(steps) == len(names) && fits(steps, names) {
			return k, true
		}
	}
	return policy.Key{}, false
}

func fits(steps, names []string) bool {
	for i := range steps {
		if steps[i] != "*" && steps[i] != names[i] {
			return false
		}
	}
	return true
}

var keyTable = policy.Keys()

// tree makes the form of a settings file of keys with dots.
func tree(set map[string]any) (policy.Value, error) {
	root := map[string]any{}
	for key, v := range set {
		at, names := root, strings.Split(key, ".")
		for _, n := range names[:len(names)-1] {
			next, ok := at[n].(map[string]any)
			if at[n] != nil && !ok {
				return policy.Value{}, notHere(key, "another key stands in its place")
			}
			if next == nil {
				next = map[string]any{}
				at[n] = next
			}
			at = next
		}
		at[names[len(names)-1]] = v
	}
	b, err := json.Marshal(root)
	if err != nil {
		return policy.Value{}, err
	}
	v, err := policy.ReadSettings(b)
	if err != nil {
		return v, refused("settings", short(err.Error()))
	}
	return v, nil
}

// rulesOf takes the list of allowed hosts: each entry a rule, or host or host:port for short.
func rulesOf(v any) ([]any, error) {
	list, ok := v.([]any)
	if !ok {
		return nil, notHere(keyAllow, "it is no list")
	}
	out, ids := []any{}, map[string]bool{}
	short := map[string]bool{}
	for _, e := range list {
		switch e := e.(type) {
		case string:
			short[e] = true
		case map[string]any:
			id, _ := e["id"].(string)
			if ids[id] || strings.HasPrefix(id, "run-") {
				return nil, notHere(keyAllow, "two rules have one id, or it begins with run-")
			}
			ids[id] = true
			out = append(out, e)
		default:
			return nil, notHere(keyAllow, "an entry is neither a rule nor a host")
		}
	}
	for i, h := range slices.Sorted(keysOf(short)) {
		rule := map[string]any{"id": fmt.Sprint("run-", i+1), "host": h}
		if host, port, cut := strings.Cut(h, ":"); cut {
			rule["host"], rule["port"] = host, json.Number(port)
		}
		out = append(out, rule)
	}
	return out, nil
}

func keysOf(m map[string]bool) func(func(string) bool) {
	return func(yield func(string) bool) {
		for k := range m {
			if !yield(k) {
				return
			}
		}
	}
}

// carrier looks at the settings that came out of a fold: each is carried out, or holds as it is, or the run is refused.
type carrier struct {
	copies  bool // the folder of the run is a live copy of one on the Mac
	root    bool // see settings.root
	command bool
	most    int
	asked   map[string]any
	there   map[string]bool         // the keys that have a value
	natural map[string]any          // see agent.natural
	out     map[string]any          // what the parts of the keeper get
	raw     map[string]policy.Value // the keys about questions
	minutes int
	calls   int
}

// only is the one value that a key has here, see asIs. A live copy is what direct means for a run on a cluster, so a policy
// that forbids the one forbids the other.
func (c *carrier) only(name string) (v any, known bool) {
	if name == "run.filesystem.mode" && c.copies {
		return "direct", true
	}
	v, known = asIs[name]
	return v, known
}

func (c *carrier) walk(v policy.Value, names []string) error {
	if len(names) > 0 {
		if k, is := keyOf(names); is {
			return c.key(k, strings.Join(names, "."), v)
		}
	}
	if v.Kind() != policy.Map {
		return notHere(strings.Join(names, "."), "this keeper does not know the key")
	}
	for _, m := range v.Members() {
		if err := c.walk(m.Value, append(slices.Clone(names), m.Name)); err != nil {
			return err
		}
	}
	return nil
}

func (c *carrier) key(k policy.Key, name string, v policy.Value) error {
	c.there[name] = true
	if !k.AppliesIn(policy.Cluster) || k.Part == policy.PartAgent && c.command {
		return nil // Unheld says the first, and a command has nothing of an agent
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if name == keyUser && c.root && string(raw) == `"root"` {
		c.out[name] = "root"
		return nil
	}
	switch name {
	case keyAnswerWait, keyAnswers, keyKinds:
		c.raw[name] = v
	case keyAgentModel, keyAgentEffort, keyAgentSignIn, keyAgentHooks, keyAgentFold, keyAgentGateway:
		var text string
		if json.Unmarshal(raw, &text) != nil {
			return notHere(name, "it is no text")
		}
		c.out[name] = text
	case keyAgentArgs, keyAgentServers:
		var list []string
		if json.Unmarshal(raw, &list) != nil {
			return notHere(name, "it is no list of texts")
		}
		c.out[name] = list
	case keyAgentSkip, keyAgentSubagents:
		var yes bool
		if json.Unmarshal(raw, &yes) != nil {
			return notHere(name, "it is not true or false")
		}
		c.out[name] = yes
	case keyAgentCeiling:
		var most int64
		if json.Unmarshal(raw, &most) != nil || most < 1 {
			return notHere(name, "it is no number")
		}
		c.out[name] = most
	case keyMinutes:
		if json.Unmarshal(raw, &c.minutes) != nil || c.minutes < 1 {
			return notHere(name, "it is no number of minutes")
		}
		if c.minutes > c.most {
			return &run.Error{Code: run.PolicyRefused, Message: "The time limit is longer than this place allows.", Details: map[string]any{"key": name}}
		}
		c.out[name] = json.Number(raw)
	case keyCalls:
		if json.Unmarshal(raw, &c.calls) != nil || c.calls < 1 || c.calls > pod.MostModelCalls {
			return notHere(name, "it is no number of calls")
		}
		c.out[name] = json.Number(raw)
	case keyMode:
		var mode string
		if json.Unmarshal(raw, &mode) != nil || mode != pod.ModeAllowlist && mode != pod.ModeBlocked {
			return notHere(name, "this keeper has the modes allowlist and blocked")
		}
		c.out[name] = mode
	case keyAllow:
		c.raw[name] = v
		var list []pod.Rule
		d := json.NewDecoder(bytes.NewReader(raw))
		d.DisallowUnknownFields()
		if err := d.Decode(&list); err != nil {
			return notHere(name, "a rule has a member that this keeper does not carry out, or one of another type")
		}
		for i := range list {
			r := &list[i]
			if r.Credential != "" || r.Schema != "" || r.ModelGateway != (pod.ModelGateway{}) || r.Protocol != "" && r.Protocol != "http" {
				return notHere(name, "this keeper has rules for HTTP, without a credential and a schema")
			}
			r.Protocol = "http"
			if r.MaxRequestBytes == 0 && v.Items()[i].Get("maxRequestBytes").Kind() == policy.Absent {
				r.MaxRequestBytes = ruleBytes
			}
		}
		c.out[name] = list
	case keyDeny:
		var list []string
		if json.Unmarshal(raw, &list) != nil {
			return notHere(name, "it is no list of hosts")
		}
		c.out[name] = list
	case keyCountry:
		var codes []string
		if json.Unmarshal(raw, &codes) != nil {
			return notHere(name, "it is no list of countries")
		}
		slices.Sort(codes)
		c.out[name] = slices.Compact(codes)
	case keyBlock:
		var list []string
		if json.Unmarshal(raw, &list) != nil {
			return notHere(name, "it is no list of addresses")
		}
		ranges := []netip.Prefix{}
		for _, a := range list {
			p, err := netip.ParsePrefix(a)
			if one, oneErr := netip.ParseAddr(a); err != nil && oneErr == nil && one.Zone() == "" {
				p, err = netip.PrefixFrom(one, one.BitLen()), nil
			}
			if err != nil || p.Addr().Is4In6() {
				return notHere(name, "an entry is no address and no range")
			}
			ranges = append(ranges, p.Masked())
		}
		c.out[name] = ranges
	case keyCPUs, keyMemory:
		// The machine has its size since before this keeper. The operator took it from the request.
		if want, there := c.asked[name]; !there || !same(want, raw) {
			return notHere(name, "a policy sets the size of the machine, and the request does not name that size")
		}
		c.out[name] = c.asked[name]
	case "log.heartbeatSeconds":
		var s float64
		if json.Unmarshal(raw, &s) != nil || s < beatSeconds {
			return notHere(name, fmt.Sprintf("a heartbeat comes every %d seconds here", beatSeconds))
		}
	default:
		is, known := c.only(name)
		if !known {
			return notHere(name, "this place does not carry out the key")
		}
		if is != nil && !same(is, raw) {
			return notHere(name, "this place has only another value of the key")
		}
	}
	return nil
}

// limits looks at the keys that a policy limits and nobody set: what this keeper then does by itself must be allowed.
func (c *carrier) limits(p *policy.Policy) error {
	for _, l := range p.Limits() {
		name := l.Key()
		k, is := keyOf(strings.Split(name, "."))
		if c.there[name] || !is || !k.AppliesIn(policy.Cluster) || k.Part == policy.PartAgent && c.command {
			continue
		}
		if _, most, _ := l.Range(); name == keyCalls && most != nil && *most >= 1 {
			// Who sets a highest number means every run, also one that names none.
			c.calls = min(int(*most), pod.MostModelCalls)
			c.out[name] = json.Number(strconv.Itoa(c.calls))
			continue
		}
		v, known := c.only(name)
		if own, is := c.natural[name]; is {
			v, known = own, true
		}
		switch {
		case name == "log.heartbeatSeconds":
			v = beatSeconds
		case known && v == nil, name == keyAllow, name == keyDeny, name == keyBlock, name == keyCountry: // an empty list is within each limit
			continue
		case !known:
			return notHere(name, "a policy limits the key, and the request does not name a value")
		}
		t, err := tree(map[string]any{"v": v})
		if err != nil {
			return err
		}
		if !l.Allows(t.Get("v")) {
			return notHere(name, "a policy does not allow the value that this place has")
		}
	}
	return nil
}

func same(want any, raw []byte) bool {
	b, err := json.Marshal(want)
	if err != nil {
		return false
	}
	if bytes.Equal(b, raw) {
		return true
	}
	var x, y float64
	return json.Unmarshal(b, &x) == nil && json.Unmarshal(raw, &y) == nil && math.Abs(x-y) == 0 && string(b) != "null" && string(raw) != "null"
}
