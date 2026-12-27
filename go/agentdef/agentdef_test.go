package agentdef

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// TestShippedDefinitions reads each definition of the product and writes it again: nothing of it is
// lost, so the types have every key it uses.
func TestShippedDefinitions(t *testing.T) {
	files, err := filepath.Glob("../../apps/Aviary/Resources/agents/*.json")
	if err != nil || len(files) < 2 {
		t.Fatalf("found %d definitions, %v", len(files), err)
	}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		definition, err := Read(data)
		if err != nil {
			t.Errorf("%s: %v", file, err)
			continue
		}
		if want := strings.TrimSuffix(filepath.Base(file), ".json"); definition.ID != want {
			t.Errorf("%s: the id is %q", file, definition.ID)
		}
		again, err := json.Marshal(definition)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(value(t, data), value(t, again)) {
			t.Errorf("%s: written again it is %s", file, again)
		}
	}
}

// The smallest definition; each case below changes one thing in it.
const small = `{"id":"a","name":"A","command":"a","install":{"script":"s","version":"1","verify":"v"}}`

func TestReadRefuses(t *testing.T) {
	if _, err := Read([]byte(small)); err != nil {
		t.Fatal(err)
	}
	with := func(more string) string { return strings.TrimSuffix(small, "}") + "," + more + "}" }
	for name, text := range map[string]string{
		"empty text": "", "open": "{", "empty": "{}", "null": "null", "a list": "[]",
		"two values":       small + " {}",
		"cut":              strings.TrimSuffix(small, "}"),
		"missing member":   strings.Replace(small, `,"verify":"v"`, "", 1),
		"unknown key":      with(`"extra":1`),
		"inner unknown":    with(`"launch":{"argv":["a"],"extra":1}`),
		"repeated key":     with(`"id":"a"`),
		"inner repeated":   with(`"launch":{"argv":["a"],"argv":["b"]}`),
		"repeated by case": with(`"ID":"b"`),
		"wrong case":       strings.Replace(small, `"id"`, `"Id"`, 1),
		"null member":      with(`"launch":null`),
		"wrong type":       strings.Replace(small, `"id":"a"`, `"id":1`, 1),
		"pattern":          strings.Replace(small, `"id":"a"`, `"id":"A b"`, 1),
		"pattern in list":  with(`"launch":{"argv":[""]}`),
		"enum":             with(`"guests":["dos"]`),
		"no text":          strings.Replace(small, `"name":"A"`, `"name":" "`, 1),
		"up in a path":     with(`"importFromHost":["~/a/../b"]`),
		"absolute path":    with(`"importFromHost":["~//a"]`),
		"line end in path": with(`"importFromHost":["~/a\nb"]`),
	} {
		if _, err := Read([]byte(text)); err == nil {
			t.Errorf("%s: %s was read", name, text)
		}
	}
	for _, path := range []string{"~/a", "~/.a/..b/c", "~/a.b"} {
		if _, err := Read([]byte(with(`"importFromHost":["` + path + `"]`))); err != nil {
			t.Error(err)
		}
	}
}

// A secret put in the wrong place is not in the error.
func TestErrorsHoldNoValue(t *testing.T) {
	_, err := Read([]byte(strings.Replace(small, `"id":"a"`, `"id":"SECRET-1"`, 1)))
	if err == nil || strings.Contains(err.Error(), "SECRET") {
		t.Error(err)
	}
}

func value(t *testing.T, data []byte) any {
	t.Helper()
	var out any
	if err := json.NewDecoder(bytes.NewReader(data)).Decode(&out); err != nil {
		t.Fatal(err)
	}
	return out
}
