package policy

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"
)

type mergeFile struct {
	Cases []struct {
		vectorCase
		Layers []struct {
			Source string  `json:"source"`
			Policy *string `json:"policy"`
			Sent   bool    `json:"sent"`
		} `json:"layers"`
		// Tree, where a case has one, is what a fold of the merged policy gives with no level.
		Tree json.RawMessage `json:"tree"`
	} `json:"cases"`
	// Orders has for each key with an order two values, and which one is stricter.
	Orders []struct {
		Key      string          `json:"key"`
		Stricter json.RawMessage `json:"stricter"`
		Other    json.RawMessage `json:"other"`
	} `json:"orders"`
}

func mergeAnswer(t *testing.T, p *Policy, err error) answerMap {
	t.Helper()
	var no *ConflictError
	if errors.As(err, &no) {
		if p != nil {
			t.Error("a policy beside a conflict")
		}
		refused := []answerMap{}
		for _, c := range no.Conflicts {
			between := []string{c.Between[0].Source, c.Between[1].Source}
			for _, part := range append(between, c.Reason, c.Path.String()) {
				if !strings.Contains(no.Error(), part) {
					t.Errorf("the message does not name %s: %v", part, no)
				}
			}
			key := c.Path.String()
			// A limit is a key of allow with its dots.
			if name, ok := strings.CutPrefix(key, "allow."); ok {
				key = KeyPath("allow", name).String()
			}
			refused = append(refused, answerMap{"key": key, "between": between})
		}
		slices.SortFunc(refused, func(a, b answerMap) int { return strings.Compare(a["key"].(string), b["key"].(string)) })
		return answerMap{"refused": refused}
	}
	if err != nil {
		t.Fatal(err)
	}
	allow := []answerMap{}
	for _, l := range p.Limits() {
		allow = append(allow, limitAnswer(l))
	}
	return answerMap{"force": p.Force(), "defaults": p.Defaults(), "allow": allow, "warnings": faultKeys(p.Warnings())}
}

func TestMergeVectors(t *testing.T) {
	var file mergeFile
	readVector(t, "merge/merge.json", &file)
	if len(file.Cases) != 62 {
		t.Errorf("%d cases; this test knows 62", len(file.Cases))
	}
	for _, c := range file.Cases {
		t.Run(c.Name, func(t *testing.T) {
			var layers []Layer
			for _, l := range c.Layers {
				layers = append(layers, Layer{Source: l.Source, Policy: policyOf(t, l.Policy), Sent: l.Sent})
			}
			p, err := MergeLayers(layers...)
			same(t, mergeAnswer(t, p, err), c.Answer)
			if c.Tree != nil {
				f, err := Fold(p, Input{})
				if err != nil {
					t.Fatal(err)
				}
				same(t, f.Tree, c.Tree)
			}
			// Whether the policies hold together does not hang on the order of the layers.
			slices.Reverse(layers)
			if _, turned := MergeLayers(layers...); (err == nil) != (turned == nil) {
				t.Errorf("the other way round: %v, not %v", turned, err)
			}
		})
	}
}

// TestOrderVectors asks Key.Stricter for each pair of the vectors, both ways round.
func TestOrderVectors(t *testing.T) {
	var file struct {
		Cases []struct {
			Key      string          `json:"key"`
			First    json.RawMessage `json:"first"`
			Second   json.RawMessage `json:"second"`
			Stricter json.RawMessage `json:"stricter"`
		} `json:"cases"`
		// Unwritten has what holds for each key when nothing is written. With null nothing limits it.
		Unwritten map[string]json.RawMessage `json:"unwritten"`
	}
	readVector(t, "orders.json", &file)
	if len(file.Cases) != 73 {
		t.Errorf("%d cases; this test knows 73", len(file.Cases))
	}
	ordered, shown := map[string]Value{}, map[string]bool{}
	for _, k := range Keys() {
		if k.Class == ClassPolicy && k.Order != OrderNone {
			ordered[k.Path] = k.Unwritten
		} else if k.Unwritten.Kind() != Absent {
			t.Errorf("%s has a built-in value and no order", k.Path)
		}
	}
	for _, c := range file.Cases {
		key := spotAt(strings.Split(c.Key, ".")).key()
		if key == nil {
			t.Fatalf("no key %s", c.Key)
		}
		// A case without second compares with nothing written.
		first, second := settingsOf(t, c.First), Value{}
		if c.Second != nil {
			second = settingsOf(t, c.Second)
			shown[key.Path] = shown[key.Path] || string(c.Stricter) != "null"
		}
		for _, pair := range [][2]Value{{first, second}, {second, first}} {
			have, ok := key.Stricter(pair[0], pair[1])
			if string(c.Stricter) == "null" {
				if ok {
					t.Errorf("%s: %s is taken for the stricter one", c.Key, have.shown())
				}
				continue
			}
			want := settingsOf(t, c.Stricter)
			// The entries of a list have no order.
			equal := have.Equal(want) || have.kind == List && len(have.items()) == len(want.items()) &&
				len(both(have, want, false).items()) == len(want.items())
			if !ok || !equal {
				t.Errorf("%s: %s is stricter than %s or %s, not %s", c.Key, have.shown(), pair[0].shown(), pair[1].shown(), c.Stricter)
			}
		}
	}
	for key, have := range ordered {
		if !shown[key] {
			t.Errorf("%s has no pair", key)
		}
		want := Value{}
		if data := file.Unwritten[key]; data == nil {
			t.Errorf("the vectors do not say what %s is when nothing is written", key)
		} else if string(data) != "null" {
			want = settingsOf(t, data)
		}
		if !have.Equal(want) {
			t.Errorf("%s: nothing written is %s here, and %s in the vectors", key, have.shown(), want.shown())
		}
	}
	if len(file.Unwritten) != len(ordered) {
		t.Errorf("%d keys without a value; %d have an order", len(file.Unwritten), len(ordered))
	}
}

// TestEveryOrder merges two documents for each key that has an order, with values written by hand. A key
// whose order is turned round in the schemas fails here.
func TestEveryOrder(t *testing.T) {
	var file mergeFile
	readVector(t, "merge/merge.json", &file)
	missing := map[string]bool{}
	for _, k := range Keys() {
		if k.Class == ClassPolicy && k.Order != OrderNone {
			missing[k.Path] = true
		}
	}
	forcing := func(id string, names []string, value json.RawMessage) *Policy {
		slot := &slot{}
		slot.put(names, settingsOf(t, value))
		force, _ := slot.finish(Path{}, nil)
		data, err := json.Marshal(force)
		if err != nil {
			t.Fatal(err)
		}
		text := fmt.Sprintf(`{schema: 1, kind: Policy, id: %s, version: 1, force: %s}`, id, data)
		return policyOf(t, &text)
	}
	for _, o := range file.Orders {
		names := strings.Split(o.Key, ".")
		key := spotAt(names).key()
		if key == nil {
			t.Fatalf("no key %s", o.Key)
		}
		if !missing[key.Path] && key.Order == OrderNone {
			t.Errorf("%s has no order", o.Key)
			continue
		}
		delete(missing, key.Path)
		a, b := forcing("a", names, o.Stricter), forcing("b", names, o.Other)
		for _, layers := range [][]Layer{{{Policy: a}, {Policy: b}}, {{Policy: b}, {Policy: a}}} {
			p, err := MergeLayers(layers...)
			if err != nil {
				t.Errorf("%s: %v", o.Key, err)
				continue
			}
			if have := p.Force().under(names...); !have.Equal(settingsOf(t, o.Stricter)) {
				t.Errorf("%s: %s holds, not %s", o.Key, have.shown(), o.Stricter)
			}
		}
	}
	for key := range missing {
		t.Errorf("no pair of values shows the order of %s", key)
	}
}

// TestMergedPolicyIsNeverWider folds and asks the gate with the merged policy: what one document
// refuses alone stays refused.
func TestMergedPolicyIsNeverWider(t *testing.T) {
	closing := policyOf(t, ptr(`{schema: 1, kind: Policy, id: closing, version: 3,
	  force: {run: {agent: {model: opus}, network: {deny: [bad.test]}}, features: {browser: false}},
	  allow: {run.network.mode: [allowlist, blocked], "mcp.servers.*.way": ["off"], run.network.tlsPassthrough: {hosts: ["*.a.test"]}}}`))
	opening := policyOf(t, ptr(`{schema: 1, kind: Policy, id: opening, version: 9,
	  force: {features: {browser: true}},
	  defaults: {run: {agent: {args: [--model, x]}, env: {ANTHROPIC_MODEL: x}}},
	  allow: {run.agent.args: ["*"], run.network.mode: [open, allowlist], mcp.servers.jira.way: ["off", connect], run.network.tlsPassthrough: {hosts: ["*"]}}}`))
	p, err := MergeLayers(Layer{Source: "a", Policy: opening}, Layer{Source: "b", Policy: closing})
	if err != nil {
		t.Fatal(err)
	}
	global := settingsOf(t, []byte(`{run: {network: {tlsPassthrough: [x.test, y.a.test]}},
	  mcp: {servers: {jira: {way: connect}}}, features: {browser: true}}`))
	flags := settingsOf(t, []byte(`{run: {network: {mode: open},
	  agent: {model: haiku, args: [--model, haiku]}, env: {ANTHROPIC_MODEL: haiku, FREE: "1"}}}`))
	f, err := Fold(p, Input{Levels: []Settings{{LevelRun, flags}, {LevelGlobal, global}}})
	if err != nil {
		t.Fatal(err)
	}
	same(t, f.Tree, json.RawMessage(`{"run":{"security":{"exclude":[]},"env":{"FREE":"1"},
	  "network":{"mode":"allowlist","tlsPassthrough":["y.a.test"],"deny":["bad.test"]},"agent":{"args":[],"model":"opus"}},
	  "mcp":{"servers":{"jira":{"way":"off"}}},"features":{"browser":false}}`))
	if p.FeatureOn("browser", Value{}) || p.MaySet(KeyPath("mcp", "servers", "jira", "way"), textOf("connect")) == nil {
		t.Error("the gate opens what one policy closes")
	}
	if len(p.RefusedArguments([]string{"--model"})) != 1 {
		t.Error("the arguments are open")
	}
	if layers := p.Layers(); len(layers) != 2 || layers[1].Policy.SHA384() != closing.SHA384() || p.SHA384() != "" {
		t.Error("the merged policy does not tell its documents")
	}
	again, err := MergeLayers(Layer{Source: "c", Policy: p})
	if err != nil || len(again.Layers()) != 2 {
		t.Errorf("merged again: %v", err)
	}
}

func ptr(text string) *string { return &text }
