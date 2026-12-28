package policy

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

const vectorRoot = "../../tests/fixtures/policy-vectors"

// The files of cases with the number of cases each. A number that changes means that the vectors
// changed, so somebody has to look.
var vectorGroups = map[string]int{
	"documents": 139, "patterns": 28, "fold": 43, "locks": 12, "gate": 61, "places": 4,
}

func readVector(t testing.TB, name string, into any) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(vectorRoot, name))
	if err != nil {
		t.Fatal(err)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(into); err != nil {
		t.Fatalf("%s: %v", name, err)
	}
}

type vectorCase struct {
	Name   string          `json:"name"`
	What   string          `json:"what"`
	Answer json.RawMessage `json:"answer"`
}

func (c vectorCase) about() vectorCase { return c }

// eachCase runs a test for every case of a group. A member that the type does not know fails.
func eachCase[C interface{ about() vectorCase }](t *testing.T, group string, run func(*testing.T, C)) {
	t.Helper()
	var file struct {
		Cases []C `json:"cases"`
	}
	readVector(t, group+".json", &file)
	if len(file.Cases) != vectorGroups[group] {
		t.Errorf("%s has %d cases; this test knows %d", group, len(file.Cases), vectorGroups[group])
	}
	names := map[string]bool{}
	for _, c := range file.Cases {
		about := c.about()
		if names[about.Name] || about.Name == "" {
			t.Errorf("%s has two cases named %q", group, about.Name)
		}
		names[about.Name] = true
		t.Run(about.Name, func(t *testing.T) { run(t, c) })
	}
}

// TestEveryGroupIsRead fails for a file that no test here reads.
func TestEveryGroupIsRead(t *testing.T) {
	files, err := os.ReadDir(vectorRoot)
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range files {
		name := strings.TrimSuffix(file.Name(), ".json")
		if _, known := vectorGroups[name]; !known && name != "keys" && name != "orders" && name != "merge" && name != "README.md" {
			t.Errorf("no test reads %s", file.Name())
		}
	}
	if len(files) != len(vectorGroups)+4 {
		t.Errorf("%d files; the tests read %d", len(files), len(vectorGroups)+4)
	}
	merges, err := os.ReadDir(filepath.Join(vectorRoot, "merge"))
	if err != nil || len(merges) != 2 {
		t.Errorf("merge has %d files; the tests read merge.json beside the README", len(merges))
	}
}

// same compares an answer with the vector's as JSON values.
func same(t *testing.T, have any, want json.RawMessage) {
	t.Helper()
	data, err := json.Marshal(have)
	if err != nil {
		t.Fatal(err)
	}
	var a, b any
	// Two spellings of one letter are one text (contract, section 1).
	if err := errors.Join(json.Unmarshal([]byte(normal(string(data))), &a), json.Unmarshal([]byte(normal(string(want))), &b)); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(a, b) {
		t.Errorf("\n got %s\nwant %s", data, want)
	}
}

func policyOf(t testing.TB, text *string) *Policy {
	t.Helper()
	if text == nil {
		return NoPolicy()
	}
	p, err := Read([]byte(*text))
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func settingsOf(t testing.TB, data []byte) Value {
	t.Helper()
	v, err := ReadSettings(data)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

type answerMap = map[string]any

func faultKeys(faults []Fault) []string {
	keys := []string{}
	for _, f := range faults {
		if f.Reason == "" {
			keys = append(keys, "a fault without a reason")
		}
		keys = append(keys, f.Path.String())
	}
	slices.Sort(keys)
	return slices.Compact(keys)
}

type documentCase struct {
	vectorCase
	Text   string `json:"text"`
	Base64 []byte `json:"base64"`
	FillTo int    `json:"fill_to"`
}

func (c documentCase) bytes() []byte {
	data := c.Base64
	if data == nil {
		data = []byte(c.Text)
	}
	return append(data, bytes.Repeat([]byte("#"), max(c.FillTo-len(data), 0))...)
}

func limitAnswer(l Limit) answerMap {
	out := answerMap{"key": l.Key()}
	if values, ok := l.Values(); ok {
		out["values"] = values
	}
	if patterns, ok := l.Patterns(); ok {
		out["patterns"] = patterns
	}
	if least, most, ok := l.Range(); ok {
		if least != nil {
			out["min"] = *least
		}
		if most != nil {
			out["max"] = *most
		}
	}
	return out
}

func documentAnswer(t *testing.T, data []byte) answerMap {
	t.Helper()
	p, err := Read(data)
	var bad *InvalidError
	if errors.As(err, &bad) {
		if p != nil {
			t.Error("a policy beside an error")
		}
		return answerMap{"valid": false, "step": bad.Step, "keys": faultKeys(bad.Faults)}
	}
	if err != nil {
		t.Fatal(err)
	}
	limits := []answerMap{}
	for _, l := range p.Limits() {
		limits = append(limits, limitAnswer(l))
	}
	answer := answerMap{"valid": true, "sha384": p.SHA384(), "policy": answerMap{
		"id": p.ID(), "version": p.Version(), "force": p.Force(), "defaults": p.Defaults(), "allow": limits,
	}}
	if len(p.Warnings()) > 0 {
		answer["warnings"] = faultKeys(p.Warnings())
	}
	return answer
}

func TestDocumentVectors(t *testing.T) {
	eachCase(t, "documents", func(t *testing.T, c documentCase) {
		same(t, documentAnswer(t, c.bytes()), c.Answer)
	})
}

type patternCase struct {
	vectorCase
	Pattern string `json:"pattern"`
	Entry   string `json:"entry"`
	Hosts   bool   `json:"hosts"`
}

func TestPatternVectors(t *testing.T) {
	eachCase(t, "patterns", func(t *testing.T, c patternCase) {
		same(t, Matches(c.Pattern, c.Entry, c.Hosts), c.Answer)
	})
}

type foldCase struct {
	vectorCase
	Levels []struct {
		Level Level           `json:"level"`
		Tree  json.RawMessage `json:"tree"`
	} `json:"levels"`
	Policy          *string  `json:"policy"`
	AgentRuleIDs    []string `json:"agent_rule_ids"`
	BuiltInExcludes []string `json:"built_in_excludes"`
}

func (c foldCase) input(t *testing.T) Input {
	t.Helper()
	in := Input{AgentRuleIDs: c.AgentRuleIDs, BuiltInExcludes: c.BuiltInExcludes}
	for _, l := range c.Levels {
		in.Levels = append(in.Levels, Settings{l.Level, settingsOf(t, l.Tree)})
	}
	return in
}

func foldAnswer(f Folded) answerMap {
	sources, locked, refused := map[string]Level{}, []string{}, []answerMap{}
	for _, s := range f.Sources {
		sources[s.Path.String()] = s.Level
	}
	for _, path := range f.Locked() {
		locked = append(locked, path.String())
	}
	slices.Sort(locked)
	for _, r := range f.Refused {
		refused = append(refused, answerMap{"level": r.Level, "key": r.Path.String(), "by_policy": r.ByPolicy})
	}
	list := func(ids []string) []string { return append([]string{}, ids...) }
	return answerMap{
		"tree": f.Tree, "sources": sources, "locked": locked, "refused": refused,
		"dropped": list(f.Dropped), "not_disabled": list(f.NotDisabled),
	}
}

func TestFoldVectors(t *testing.T) {
	eachCase(t, "fold", func(t *testing.T, c foldCase) {
		f, err := Fold(policyOf(t, c.Policy), c.input(t))
		if err != nil {
			t.Fatal(err)
		}
		same(t, foldAnswer(f), c.Answer)
	})
}

type lockCase struct {
	vectorCase
	Policy *string `json:"policy"`
	Key    string  `json:"key"`
}

func TestLockVectors(t *testing.T) {
	eachCase(t, "locks", func(t *testing.T, c lockCase) {
		p := policyOf(t, c.Policy)
		path, err := ParsePath(c.Key)
		if err != nil {
			t.Fatal(err)
		}
		lock, ok := p.Lock(path)
		if !ok {
			same(t, nil, c.Answer)
			return
		}
		answer := answerMap{"id": p.ID(), "version": p.Version(), "locked": lock.Locked}
		if lock.Choices != nil {
			answer["choices"] = lock.Choices
		}
		if lock.Minimum != nil {
			answer["minimum"] = *lock.Minimum
		}
		if lock.Maximum != nil {
			answer["maximum"] = *lock.Maximum
		}
		same(t, answer, c.Answer)
	})
}

type placeCase struct {
	vectorCase
	Policy *string `json:"policy"`
	Place  Place   `json:"place"`
}

func TestPlaceVectors(t *testing.T) {
	eachCase(t, "places", func(t *testing.T, c placeCase) {
		keys := []string{}
		for _, path := range policyOf(t, c.Policy).ForcedWithoutMeaning(c.Place) {
			keys = append(keys, path.String())
		}
		same(t, keys, c.Answer)
	})
}
