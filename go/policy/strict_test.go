package policy

import (
	"bytes"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"testing"
)

func scan(line string, char *rune, hex *string) (int, error) {
	return fmt.Sscanf(line, "%x %s", char, hex)
}

func hexOf(text string) string { return hex.EncodeToString([]byte(text)) }

const head = "schema: 1\nkind: Policy\nid: acme\nversion: 3\n"

// TestStricterReadings holds the places where the contract is silent, or where the vectors have no case,
// to the reading that opens nothing.
func TestStricterReadings(t *testing.T) {
	for _, c := range []struct{ name, pattern, entry string }{
		{"a step behind a combining mark", "/U/x/", "/U/x/../\u0301y"},
		{"a mark behind the slash", "/U/", "/U/\u0301x"},
		{"a step up at the end", "/U/", "/U/x/.."},
		{"an empty step", "/U/", "/U//etc"},
		{"the folder itself", "/U/", "/U/"},
		{"a star inside the domain", "*.*", "a.b"},
		{"an empty name", "*.b.test", "a..b.test"},
		{"a name that begins with a dot", "*.b.test", ".a.b.test"},
		{"an empty name before a longer domain", "*.test", "a..b.test"},
		{"no name", "*.b.test", ".b.test"},
	} {
		if Matches(c.pattern, c.entry, false) || Matches(c.pattern, c.entry, true) {
			t.Errorf("%s: %q matches %q", c.name, c.pattern, c.entry)
		}
	}
	for _, c := range []struct{ name, body, step string }{
		{"a range that limits nothing", "allow: {run.vm.cpus: {max: .nan}}", "yaml"},
		{"schema 0", "", "schema"},
		{"a range over the mapped addresses", "force: {run: {network: {blockAddresses: ['::ffff:0:0/90']}}}", "meaning"},
		{"a step in a folder", "force: {run: {filesystem: {volumes: [/a, /a/b]}}}", "meaning"},
	} {
		text := head + c.body
		if c.name == "schema 0" {
			text = strings.Replace(head, "schema: 1", "schema: 0", 1)
		}
		_, err := Read([]byte(text))
		var bad *InvalidError
		if !errors.As(err, &bad) || string(bad.Step) != c.step {
			t.Errorf("%s: %v", c.name, err)
		}
	}
}

// TestForcedNetworkValues has the values that the gateway or a build would refuse later.
func TestForcedNetworkValues(t *testing.T) {
	for _, c := range []struct{ body, want string }{
		{`run: {network: {allow: [{id: a, host: localhost}]}}`, `["force.run.network.allow[0].host"]`},
		{`run: {network: {allow: [{id: a, host: 10.0.0.1}]}}`, `["force.run.network.allow[0].host"]`},
		{`run: {network: {allow: [{id: a, host: API.example.com}]}}`, `["force.run.network.allow[0].host"]`},
		{`run: {network: {allow: [{id: a, host: "*.com"}]}}`, `["force.run.network.allow[0].host"]`},
		{`run: {network: {allow: [{id: mac-loopback-1, host: a.test}]}}`, `["force.run.network.allow[0].id"]`},
		{`run: {network: {allow: [{id: a, host: x.a.test, methods: [GET]}], tlsPassthrough: ["*.a.test"]}}`, `["force.run.network.allow[0].host"]`},
		{`run: {network: {allow: [{id: a, host: "*.a.test", methods: [GET]}], tlsPassthrough: [x.a.test]}}`, `["force.run.network.allow[0].host"]`},
		{`run: {network: {tlsPassthrough: ["*.com"]}}`, `["force.run.network.tlsPassthrough[0]"]`},
		{`run: {network: {blockCountries: [KP, ZZ]}}`, `["force.run.network.blockCountries[1]"]`},
		{`image: {build: {network: {mode: open}}}`, `["force.image.build.network.mode"]`},
	} {
		_, err := Read([]byte(head + "force: {" + c.body + "}"))
		var bad *InvalidError
		if !errors.As(err, &bad) || bad.Step != StepMeaning {
			t.Errorf("%s: %v", c.body, err)
			continue
		}
		same(t, faultKeys(bad.Faults), []byte(c.want))
		p := policyOf(t, ptr(head+"defaults: {"+c.body+"}"))
		same(t, faultKeys(p.Warnings()), []byte(strings.ReplaceAll(c.want, "force", "defaults")))
	}
	p := policyOf(t, ptr(head+`force: {run: {network: {allow: [{id: a, host: x.a.test}, {id: b, host: b.test, methods: [GET, POST], paths: [/x]}], tlsPassthrough: ["*.a.test"]}}}
allow: {run.guest.user: [root]}`))
	same(t, faultKeys(p.Warnings()), []byte(`["allow.run.guest.user"]`))
}

func folded(t *testing.T, policy string, levels ...Settings) Folded {
	t.Helper()
	f, err := Fold(policyOf(t, &policy), Input{Levels: levels})
	if err != nil {
		t.Fatal(err)
	}
	return f
}

// TestNoLevelGoesAroundThePolicy has the ways a lower level could try to undo a forced value.
func TestNoLevelGoesAroundThePolicy(t *testing.T) {
	forced := head + "force: {run: {profile: strict}}"
	mode := []string{"run", "network", "mode"}
	for name, level := range map[string]string{
		"a map in place of the value":   `{run: {network: {mode: {x: open}}}}`,
		"a value in place of the map":   `{run: {network: open}}`,
		"a value in place of the whole": `{run: open}`,
		"an empty map":                  `{run: {network: {mode: {}}}}`,
		"null":                          `{run: {network: {mode: null}}}`,
	} {
		for _, at := range []Level{LevelDefault, LevelGlobal, LevelProject, LevelRun} {
			f := folded(t, forced, Settings{at, settingsOf(t, []byte(level))})
			if have := f.Tree.under(mode...); !have.isText("allowlist") {
				t.Errorf("%s at %s: the mode is %s", name, at, have.shown())
			}
		}
	}
	// A limit with values fills the key when all of them were refused, and comes to an end when a lower
	// level leaves no place for it.
	limited := head + "allow: {run.network.mode: [blocked, allowlist]}"
	f := folded(t, limited, Settings{LevelGlobal, settingsOf(t, []byte(`{run: {network: {mode: open}}}`))})
	if have := f.Tree.under(mode...); !have.isText("blocked") {
		t.Errorf("the first allowed value is %s", have.shown())
	}
	f = folded(t, limited,
		Settings{LevelDefault, settingsOf(t, []byte(`{run: closed}`))},
		Settings{LevelGlobal, settingsOf(t, []byte(`{run: {network: {mode: open}}}`))})
	if have := f.Tree.under(mode...); have.isText("open") {
		t.Error("a refused value came through")
	}
	// Only the policy itself feeds its levels.
	f = folded(t, forced, Settings{LevelPolicy, settingsOf(t, []byte(`{run: {network: {mode: open}}}`))})
	if have := f.Tree.under(mode...); !have.isText("allowlist") || len(f.Refused) != 1 {
		t.Errorf("a level that claims to be the policy: %s", have.shown())
	}
	if _, err := Fold(NoPolicy(), Input{Levels: []Settings{{Level: "admin", Tree: mapOf()}}}); err == nil {
		t.Error("an unknown level is taken")
	}
	// A project cannot put an empty map where only the person may set a value.
	f = folded(t, head, Settings{LevelProject, settingsOf(t, []byte(`{features: {browser: {}}}`))},
		Settings{LevelRun, settingsOf(t, []byte(`{}`))})
	if have := f.Tree.under("features", "browser"); have.Kind() != Absent {
		t.Errorf("a project sets features.browser to %s", have.shown())
	}
}

// TestUnusablePresets: a limit whose first value fits no run is found after the fold.
func TestUnusablePresets(t *testing.T) {
	f := folded(t, head+"allow: {run.vm.cpus: [four]}\ndefaults: {run: {network: {quic: true}}}",
		Settings{LevelRun, settingsOf(t, []byte(`{run: {vm: {cpus: 8}}}`))})
	same(t, faultKeys(f.Unusable()), []byte(`["allow.run.vm.cpus","defaults.run.network.quic"]`))
}

// TestAPolicyDoesNotChange: what a caller does with a list it got must not reach the policy.
func TestAPolicyDoesNotChange(t *testing.T) {
	text := head + "force: {run: {ports: ['3000']}}\nallow: {run.vm.cpus: [4]}"
	p := policyOf(t, &text)
	before, _ := p.Force().MarshalJSON()
	p.Force().Members()[0].Value = textOf("x")
	p.Force().under("run", "ports").Items()[0] = textOf("9999")
	values, _ := p.Limits()[0].Values()
	values[0] = numberOf(64)
	keys := Keys()
	for i := range keys {
		if len(keys[i].Chains) > 0 {
			keys[i].Chains[0][0] = textOf("x")
		}
	}
	after, _ := p.Force().MarshalJSON()
	if !bytes.Equal(before, after) || p.MaySet(KeyPath("run", "vm", "cpus"), numberOf(64)) == nil {
		t.Error("the policy changed")
	}
	if Keys()[0].Chains != nil && Keys()[0].Chains[0][0].isText("x") || spotAt([]string{"run", "network", "mode"}).key().Chains[0][0].isText("x") {
		t.Error("the key table changed")
	}
}

// TestLargeFiles: the largest file of each kind must not cost more than its size says. The test has no
// clock of its own; a cost that grows with the square runs into the limit of go test.
func TestLargeFiles(t *testing.T) {
	fill := func(before, after string, entry func(int) string) string {
		var out strings.Builder
		out.WriteString(head + before)
		for i := 0; out.Len() < MaxFile-len(after)-64; i++ {
			out.WriteString(entry(i))
		}
		return out.String() + after
	}
	entry := func(form string) func(int) string { return func(i int) string { return fmt.Sprintf(form, i) } }
	for name, text := range map[string]string{
		"brackets":        fill("force: ", "", entry("[")),
		"unknown keys":    fill("force: {", "}", entry("k%d: 1,")),
		"nested unknowns": fill("force: {", "}", entry("k%d: {a: {b: c}},")),
		"variables":       fill("force: {run: {env: {", "}}}", entry("K%d: x,")),
		"hosts":           fill("force: {run: {network: {deny: [", "]}}}", entry("h%d.test,")),
		"folders":         fill("force: {run: {filesystem: {volumes: [", "]}}}", entry("/a/%d,")),
		"patterns":        fill("allow: {run.network.allow: {hosts: [", "]}}", entry("'*.h%d.test',")),
		"values":          fill("allow: {run.agent.model: [", "]}", entry("m%d,")),
		"limits":          fill("allow: {", "}", entry("mcp.servers.s%d.way: ['off'],")),
		"one long text":   head + "force: {run: {env: {A: '" + strings.Repeat("e\u0301", 300000) + "'}}}",
		"marks":           head + "force: {run: {env: {A: 'e" + strings.Repeat("\u0323\u0301", 200000) + "'}}}",
	} {
		p, err := Read([]byte(text))
		if err != nil {
			if len(err.Error()) > 1<<14 {
				t.Errorf("%s: a message of %d bytes", name, len(err.Error()))
			}
			continue
		}
		if _, err := Fold(p, Input{Levels: []Settings{{LevelRun, p.Force()}, {LevelRun, p.Force()}}}); err != nil {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := MergeLayers(Layer{Policy: p}, Layer{Policy: policyOf(t, ptr(head+"allow: {run.network.allow: ['*.test']}"))}); err == nil {
			t.Errorf("%s: two documents of one id and version hold together", name)
		}
		other := strings.Replace(text, "id: acme", "id: user", 1)
		if _, err := MergeLayers(Layer{Policy: p}, Layer{Policy: policyOf(t, &other)}); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	// Many entries of a level against many patterns.
	p := policyOf(t, ptr(fill("allow: {run.network.tlsPassthrough: {hosts: [", "]}}", entry("'*.h%d.test',"))))
	level := settingsOf(t, []byte(fill("run: {network: {tlsPassthrough: [", "]}}", entry("x.h%d.b.test,"))))
	f, err := Fold(p, Input{Levels: []Settings{{LevelGlobal, level}}})
	if err != nil || len(f.Tree.under("run", "network", "tlsPassthrough").items()) != 0 {
		t.Errorf("many entries: %v", err)
	}
}

// FuzzRead gives any bytes to the reader of a policy. What it takes must hold in every later step.
func FuzzRead(f *testing.F) {
	var file struct {
		Cases []documentCase `json:"cases"`
	}
	readVector(f, "documents.json", &file)
	for _, c := range file.Cases {
		if c.FillTo == 0 {
			f.Add(c.bytes())
		}
	}
	level, err := ReadSettings([]byte(`{run: {profile: direct, network: {mode: open, allow: [{id: a, host: a.test}]}, env: {A: b}}, features: {browser: true}}`))
	if err != nil {
		f.Fatal(err)
	}
	other, err := Read([]byte(`{schema: 1, kind: Policy, id: other, version: 1, force: {run: {profile: strict}}, allow: {"mcp.servers.*.way": ["off"], run.vm.cpus: {max: 4}}}`))
	if err != nil {
		f.Fatal(err)
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		p, err := Read(data)
		if err != nil {
			var bad *InvalidError
			if p != nil || !errors.As(err, &bad) || len(bad.Faults) == 0 {
				t.Fatalf("policy %v with error %v", p, err)
			}
			for _, fault := range bad.Faults {
				// A key of allow stands in its path as the file has it, with every dot.
				if at := fault.Path.String(); at != "" && !strings.HasPrefix(at, "allow") {
					if _, err := ParsePath(at); err != nil {
						t.Fatalf("the path %s cannot be read again", at)
					}
				}
			}
			return
		}
		for _, w := range (&meaning{}).keys(p.Force(), "") {
			if lock, ok := p.Lock(KeyPath(w.names...)); !ok || !lock.Locked && spotAt(w.names).key().Merge == "" {
				t.Fatalf("the forced key %v has no lock", w.names)
			}
		}
		out, err := Fold(p, Input{Levels: []Settings{{LevelRun, level}}})
		if err != nil {
			t.Fatal(err)
		}
		for _, forced := range (&meaning{}).keys(p.Force(), "") {
			have := out.Tree.under(forced.names...)
			if forced.value.kind != List && forced.value.kind != Map && !have.Equal(forced.value) {
				t.Fatalf("%v is %s and not the forced %s", forced.names, have.shown(), forced.value.shown())
			}
		}
		out.Unusable()
		merged, err := MergeLayers(Layer{Source: "a", Policy: p}, Layer{Source: "b", Policy: other})
		if err != nil {
			var no *ConflictError
			if !errors.As(err, &no) || len(no.Conflicts) == 0 {
				t.Fatal(err)
			}
			return
		}
		// What one document refuses, the merged one refuses too.
		for _, alone := range []*Policy{p, other} {
			for _, name := range [][]string{{"run", "network", "mode"}, {"run", "vm", "cpus"}, {"mcp", "servers", "a", "way"}, {"features", "browser"}} {
				limit, limited := alone.limits.find(name)
				for _, v := range []Value{textOf("open"), textOf("copy"), numberOf(3), numberOf(9), boolOf(true)} {
					if limited && !limit.Allows(v) && merged.MaySet(KeyPath(name...), v) == nil {
						t.Fatalf("merged, %v may be %s", name, v.shown())
					}
				}
			}
		}
	})
}
