package policy

import (
	"errors"
	"strings"
	"testing"
)

func numbers(values ...float64) []*float64 {
	out := make([]*float64, len(values))
	for i := range values {
		out[i] = &values[i]
	}
	return out
}

func texts(words ...string) []Value {
	out := make([]Value, len(words))
	for i, w := range words {
		out[i] = Value{kind: Text, text: w}
	}
	return out
}

func accessTable(t *testing.T) *Table {
	t.Helper()
	ends := numbers(5, 480)
	table, err := NewTable("AccessPolicy",
		Row{Key: Key{Path: "session.minutes", Order: OrderLower, Unwritten: numberOf(60)}, Holds: Number, Whole: true, Least: ends[0], Most: ends[1]},
		Row{Key: Key{Path: "sign-in.factor", Order: OrderChains, Chains: [][]Value{texts("key", "code", "none")}, Unwritten: texts("code")[0]},
			Holds: Text, Words: []string{"key", "code", "none"}},
		Row{Key: Key{Path: "teams.*.roles", Merge: MergeCeiling, Order: OrderFewer}, Holds: List},
		Row{Key: Key{Path: "title"}, Holds: Text},
		// Names that mean something in the table of Aviary.
		Row{Key: Key{Path: "run.profile"}, Holds: Text},
		Row{Key: Key{Path: "run.env"}, Holds: Text},
		Row{Key: Key{Path: "run.guest.user"}, Holds: Text},
		Row{Key: Key{Path: "theme", Class: ClassPreference}, Holds: Text},
	)
	if err != nil {
		t.Fatal(err)
	}
	return table
}

func accessPolicy(t *testing.T, table *Table, id, body string) *Policy {
	t.Helper()
	p, err := table.Read([]byte("schema: 1\nkind: AccessPolicy\nid: " + id + "\nversion: 1\n" + body))
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestAnotherKindIsReadAndMerged(t *testing.T) {
	table := accessTable(t)
	a := accessPolicy(t, table, "a", `
force: {sign-in: {factor: code}, run: {profile: strict, guest: {user: root}}, teams: {x: {roles: [reader, writer]}}}
allow: {session.minutes: {min: 10, max: 120}}
defaults: {session: {minutes: 30}}`)
	b := accessPolicy(t, table, "b", `
force: {sign-in: {factor: key}, teams: {x: {roles: [reader]}}}
allow: {session.minutes: {max: 60}}`)
	if a.Kind() != "AccessPolicy" || table.Kind() != a.Kind() || len(table.Keys()) != 8 {
		t.Errorf("%s, %d keys", a.Kind(), len(table.Keys()))
	}
	p, err := MergeLayers(Layer{Source: "a", Policy: a}, Layer{Source: "b", Policy: b})
	if err != nil {
		t.Fatal(err)
	}
	same(t, answerMap{"force": p.Force(), "defaults": p.Defaults()}, []byte(`{
	  "force": {"sign-in": {"factor": "key"}, "run": {"profile": "strict", "guest": {"user": "root"}}, "teams": {"x": {"roles": ["reader"]}}},
	  "defaults": {"session": {"minutes": 30}}}`))
	lock, _ := p.Lock(KeyPath("session", "minutes"))
	if lock.Locked || *lock.Minimum != 10 || *lock.Maximum != 60 {
		t.Errorf("%+v", lock)
	}
	if lock, _ := p.Lock(KeyPath("sign-in", "factor")); !lock.Locked {
		t.Error("a forced key is open")
	}
	// A profile is a word like any other here, and sets nothing.
	if _, said := p.Lock(KeyPath("run", "network", "mode")); said {
		t.Error("the word strict set a key of Aviary")
	}
}

func TestAnotherKindStaysApart(t *testing.T) {
	table := accessTable(t)
	p := accessPolicy(t, table, "a", "")
	ours := policyOf(t, ptr("{schema: 1, kind: Policy, id: b, version: 1}"))
	if _, err := MergeLayers(Layer{Source: "a", Policy: p}, Layer{Source: "b", Policy: ours}); !errors.Is(err, ErrKinds) {
		t.Errorf("two kinds were merged: %v", err)
	}
	if _, err := Fold(p, Input{}); !errors.Is(err, ErrNoAnswer) {
		t.Errorf("the fold took another kind: %v", err)
	}
	if err := p.MaySet(KeyPath("run", "network", "mode"), texts("open")[0]); err == nil {
		t.Error("the gate took another kind")
	}
	for _, kind := range []string{"Policy", "accesspolicy", "AccessPolicy2", ""} {
		if _, err := table.Read([]byte("{schema: 1, kind: \"" + kind + "\", id: a, version: 1}")); err == nil {
			t.Errorf("read a document of the kind %q", kind)
		}
	}
	if _, err := Read([]byte("{schema: 1, kind: AccessPolicy, id: a, version: 1}")); err == nil {
		t.Error("another kind was read as Policy")
	}
}

func TestFaultsInADocumentOfAnotherKind(t *testing.T) {
	table := accessTable(t)
	for body, at := range map[string]string{
		"force: {session: {minutes: 4}}":                                                 "force.session.minutes",
		"force: {session: {minutes: 10.5}}":                                              "force.session.minutes",
		"force: {sign-in: {factor: sms}}":                                                "force.sign-in.factor",
		"force: {failClosed: true}":                                                      "force.failClosed",
		"force: {theme: dark}":                                                           "force.theme",
		"allow: {title: {max: 3}}":                                                       "allow.title",
		"allow: {run.network.mode: [open]}":                                              "allow.run.network.mode",
		"allow: {sign-in.factor: [key]}\ndefaults: {sign-in: {factor: none}}":            "defaults.sign-in.factor",
		"allow: {session.minutes: {max: 20}}\nforce: {session: {minutes: 10}}":           "allow.session.minutes",
		"allow: {\"teams.*.roles\": {names: [a]}}\ndefaults: {teams: {x: {roles: [b]}}}": "defaults.teams.x.roles",
	} {
		_, err := table.Read([]byte("schema: 1\nkind: AccessPolicy\nid: a\nversion: 1\n" + body))
		if err == nil || !strings.Contains(err.Error(), at) {
			t.Errorf("%s: %v", body, err)
		}
	}
	p := accessPolicy(t, table, "a", "allow: {sign-in.factor: [none, key]}")
	if len(p.Warnings()) != 1 {
		t.Errorf("code gives way to none: %v", p.Warnings())
	}
}

func TestTablesThatAreRefused(t *testing.T) {
	word := func(path string) Row { return Row{Key: Key{Path: path}, Holds: Text} }
	chains := func(chains ...[]Value) Row {
		return Row{Key: Key{Path: "a", Order: OrderChains, Chains: chains}, Holds: Text}
	}
	ends := numbers(1, 2)
	for name, rows := range map[string][]Row{
		"no key":                     {},
		"an empty path":              {word("")},
		"a step without a name":      {word("a..b")},
		"a path too deep":            {word(strings.Repeat("a.", 16) + "a")},
		"a key twice":                {word("a.b"), word("a.b")},
		"a star twice":               {word("a.*"), word("a.*")},
		"below a key":                {word("a"), word("a.b")},
		"above a key":                {word("a.b"), word("a")},
		"below a star":               {word("a.*"), word("a.*.b")},
		"nothing in it":              {{Key: Key{Path: "a"}}},
		"a map in it":                {{Key: Key{Path: "a"}, Holds: Map}},
		"a list rule without a list": {{Key: Key{Path: "a", Merge: MergeAdd}, Holds: Text}},
		"no such class":              {{Key: Key{Path: "a", Class: "x"}, Holds: Text}},
		"no such order":              {{Key: Key{Path: "a", Order: "x"}, Holds: Text}},
		"words of a number":          {{Key: Key{Path: "a"}, Holds: Number, Words: []string{"x"}}},
		"a range of a text":          {{Key: Key{Path: "a"}, Holds: Text, Least: ends[0]}},
		"an empty range":             {{Key: Key{Path: "a"}, Holds: Number, Least: ends[1], Most: ends[0]}},
		"lower texts":                {{Key: Key{Path: "a", Order: OrderLower}, Holds: Text}},
		"fewer numbers":              {{Key: Key{Path: "a", Order: OrderFewer}, Holds: Number}},
		"a built-in value of none":   {{Key: Key{Path: "a", Order: OrderLower, Unwritten: numberOf(9)}, Holds: Number, Most: ends[1]}},
		"built in without an order":  {{Key: Key{Path: "a", Unwritten: numberOf(1)}, Holds: Number}},
		"no chains":                  {chains()},
		"a chain of one":             {chains(texts("x"))},
		"a chain with one twice":     {chains(texts("x", "y", "x"))},
		"chains that contradict":     {chains(texts("x", "y"), texts("y", "x"))},
		"a chain of other values":    {chains([]Value{numberOf(1), numberOf(2)})},
		"chains without the order":   {{Key: Key{Path: "a", Chains: [][]Value{texts("x", "y")}}, Holds: Text}},
	} {
		if table, err := NewTable("Other", rows...); !errors.Is(err, ErrTable) || table != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	for _, kind := range []string{"", "Policy", "other", "Two Words"} {
		if _, err := NewTable(kind, word("a")); !errors.Is(err, ErrTable) {
			t.Errorf("the kind %q: %v", kind, err)
		}
	}
	// A named step beside a star is fine, and the table of Aviary stays as it is.
	before := len(Keys())
	if _, err := NewTable("Other", word("a.*.b"), word("a.c.b"), word("a.*.d")); err != nil {
		t.Error(err)
	}
	if _, err := Read([]byte("{schema: 1, kind: Policy, id: a, version: 1}")); err != nil || len(Keys()) != before {
		t.Errorf("the table of Aviary changed: %v", err)
	}
}
