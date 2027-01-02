package policy

import (
	"fmt"
	"math/rand/v2"
	"slices"
	"strings"
	"testing"
)

// limitedKeys are the keys that the generated documents limit and preset, with their values in YAML.
var limitedKeys = []struct {
	path   string
	number bool
	values []string
}{
	{path: "run.profile", values: []string{"strict", "open-network", "direct", "full-access"}},
	{path: "run.network.mode", values: []string{"open", "allowlist", "agent-mcp", "blocked"}},
	{path: "run.filesystem.mode", values: []string{"isolated", "direct"}},
	{path: "run.guest.user", values: []string{"agent", "root"}},
	{path: "run.changes.apply", values: []string{"manual", "auto"}},
	{path: "run.vm.cpus", number: true, values: []string{"1", "2", "4", "8"}},
	{path: "run.maxMinutes", number: true, values: []string{"10", "30", "100"}},
	{path: "run.maxModelCalls", number: true, values: []string{"10", "30", "100"}},
}

// nested writes a key with its value as a flow mapping, such as {run: {vm: {cpus: 2}}}.
func nested(path, value string) string {
	names := strings.Split(path, ".")
	return "{" + strings.Join(names, ": {") + ": " + value + strings.Repeat("}", len(names))
}

// section writes several keys as one flow mapping.
func section(values map[string]string) string {
	type node struct {
		leaf  string
		below map[string]*node
	}
	top := &node{below: map[string]*node{}}
	for path, value := range values {
		at := top
		for _, name := range strings.Split(path, ".") {
			if at.below[name] == nil {
				at.below[name] = &node{below: map[string]*node{}}
			}
			at = at.below[name]
		}
		at.leaf = value
	}
	var write func(*node) string
	write = func(n *node) string {
		if n.leaf != "" {
			return n.leaf
		}
		var parts []string
		for name, below := range n.below {
			parts = append(parts, name+": "+write(below))
		}
		slices.Sort(parts)
		return "{" + strings.Join(parts, ", ") + "}"
	}
	return write(top)
}

// document makes a policy that limits and presets some of the keys, and may force a profile. It is nil when the reading refuses it.
func document(r *rand.Rand, id string) (*Policy, string) {
	allow, defaults, force := []string{}, map[string]string{}, "{}"
	if r.IntN(5) == 0 {
		profiles := limitedKeys[0].values
		force = "{run: {profile: " + profiles[r.IntN(len(profiles))] + "}}"
	}
	for _, key := range limitedKeys {
		// A document cannot force a key and limit or preset it.
		if force != "{}" && key.path == "run.profile" {
			continue
		}
		if r.IntN(3) == 0 {
			if key.number {
				allow = append(allow, fmt.Sprintf("%s: {max: %s}", key.path, key.values[r.IntN(len(key.values))]))
			} else {
				set := slices.Clone(key.values)
				r.Shuffle(len(set), func(i, j int) { set[i], set[j] = set[j], set[i] })
				allow = append(allow, fmt.Sprintf("%s: [%s]", key.path, strings.Join(set[:1+r.IntN(len(set)-1)], ", ")))
			}
		}
		if r.IntN(3) == 0 {
			defaults[key.path] = key.values[r.IntN(len(key.values))]
		}
	}
	text := fmt.Sprintf("schema: 1\nkind: Policy\nid: %s\nversion: 1\nforce: %s\ndefaults: %s\nallow: {%s}\n",
		id, force, section(defaults), strings.Join(allow, ", "))
	p, err := Read([]byte(text))
	if err != nil {
		return nil, text
	}
	return p, text
}

// notLooser holds a merged answer against the one of each document alone, with no level: a value of a
// document that is inside every limit is not given up for a looser one.
func notLooser(t *testing.T, n int, merged *Policy, layers []Layer, texts []string) {
	t.Helper()
	all, err := Fold(merged, Input{})
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range layers {
		alone, err := Fold(l.Policy, Input{})
		if err != nil {
			t.Fatal(err)
		}
		for _, key := range limitedKeys[1:] {
			names := strings.Split(key.path, ".")
			own, got := alone.Tree.under(names...), all.Tree.under(names...)
			_, forced := merged.forced(names)
			// A forced value goes before every preset, and a value that only stands in for a refused one is
			// no wish of its document.
			if own.kind == Absent || standsIn(alone, key.path) || forced || slices.ContainsFunc(layers, func(x Layer) bool {
				limit, ok := x.Policy.limits.find(names)
				return ok && !limit.Allows(own)
			}) {
				continue
			}
			best, known := spotAt(names).key().Stricter(own, got)
			if got.kind == Absent || known && !best.Equal(got) {
				t.Fatalf("case %d: %s of %s is %s, merged %s\n%q", n, key.path, l.Source, own.shown(), got.shown(), texts)
			}
		}
	}
}

func standsIn(f Folded, path string) bool {
	return slices.ContainsFunc(f.Refused, func(x Refused) bool { return x.ByPolicy && x.Path.String() == path })
}

// Two of three presets have no order, and the third is looser than one of them: it does not hold for being first.
func TestALooserPresetDoesNotHoldForBeingFirst(t *testing.T) {
	mode := func(id, mode string) Layer {
		text := "schema: 1\nkind: Policy\nid: " + id + "\nversion: 1\ndefaults: {run: {network: {mode: " + mode + "}}}\n"
		return Layer{Source: id, Policy: policyOf(t, &text), Sent: id != "a"}
	}
	merged, err := MergeLayers(mode("a", "open"), mode("b", "allowlist"), mode("c", "agent-mcp"))
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := merged.Defaults().under("run", "network", "mode").Text(); got != "allowlist" {
		t.Errorf("the preset is %s", got)
	}
	if w := merged.Warnings(); len(w) != 1 || !strings.Contains(w[0].Reason, "the one of b") {
		t.Errorf("%v", w)
	}
}

// TestALimitedKeyKeepsAValueInside folds generated documents, one or merged. A key that a limit refused
// a value for has a value, and every value is inside the limit of every document. A document merged
// with an empty one answers as it does alone.
func TestALimitedKeyKeepsAValueInside(t *testing.T) {
	r := rand.New(rand.NewPCG(7, 11))
	empty := policyOf(t, ptr("schema: 1\nkind: Policy\nid: empty\nversion: 1\n"))
	folded := 0
	for n := range 20000 {
		var layers []Layer
		var texts []string
		for i := range 1 + r.IntN(3) {
			p, text := document(r, fmt.Sprintf("p%d", i))
			if p != nil {
				layers = append(layers, Layer{Source: fmt.Sprint("layer ", i), Policy: p, Sent: i > 0})
				texts = append(texts, text)
			}
		}
		if len(layers) == 0 {
			continue
		}
		var in Input
		for _, level := range []Level{LevelGlobal, LevelRun} {
			key := limitedKeys[r.IntN(len(limitedKeys))]
			if r.IntN(3) == 0 {
				in.Levels = append(in.Levels, Settings{level, settingsOf(t, []byte(nested(key.path, key.values[r.IntN(len(key.values))])))})
			}
		}
		merged, err := MergeLayers(layers...)
		if err != nil {
			continue
		}
		f, err := Fold(merged, in)
		if err != nil {
			t.Fatal(err)
		}
		folded++
		for _, key := range limitedKeys {
			names := strings.Split(key.path, ".")
			value := f.Tree.under(names...)
			refused := slices.ContainsFunc(f.Refused, func(x Refused) bool { return x.ByPolicy && x.Path.String() == key.path })
			for _, l := range layers {
				limit, ok := l.Policy.limits.find(names)
				if !ok {
					continue
				}
				if value.kind != Absent && !limit.Allows(value) {
					t.Fatalf("case %d: %s is outside a limit: %s\n%q %v", n, key.path, value.shown(), texts, in)
				}
				for _, other := range layers {
					preset := other.Policy.defaults.under(names...)
					refused = refused || preset.kind != Absent && !limit.Allows(preset)
				}
			}
			if refused && value.kind == Absent {
				t.Fatalf("case %d: %s has no value\n%q %v", n, key.path, texts, in)
			}
		}
		notLooser(t, n, merged, layers, texts)
		alone, err := Fold(layers[0].Policy, in)
		if err != nil {
			t.Fatal(err)
		}
		with, err := MergeLayers(layers[0], Layer{Source: "empty", Policy: empty})
		if err != nil {
			t.Fatal(err)
		}
		both, err := Fold(with, in)
		if err != nil {
			t.Fatal(err)
		}
		for _, key := range limitedKeys {
			names := strings.Split(key.path, ".")
			if a, b := alone.Tree.under(names...), both.Tree.under(names...); a.kind != b.kind || a.kind != Absent && !a.Equal(b) {
				t.Fatalf("case %d: %s alone %s, merged with an empty document %s\n%s", n, key.path, a.shown(), b.shown(), texts[0])
			}
		}
	}
	if folded < 7000 {
		t.Errorf("only %d cases were folded", folded)
	}
}
