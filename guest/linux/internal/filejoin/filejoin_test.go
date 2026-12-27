package filejoin

import (
	"encoding/json"
	"reflect"
	"testing"
)

var servers = JSON{Keys: []Key{
	{Name: "servers", Levels: 1, Strict: true},
	{Name: "folders", Levels: 2, Keep: []string{"trusted"}},
}}

func TestJSONJoin(t *testing.T) {
	for _, c := range []struct{ name, old, add, want string }{
		{"other keys stay", `{"a":1,"servers":{"mine":{"x":1}}}`, `{"servers":{"new":{"y":2}},"b":[3]}`,
			`{"a":1,"b":[3],"servers":{"mine":{"x":1},"new":{"y":2}}}`},
		{"a key without a rule is set whole", `{"a":{"x":1}}`, `{"a":{"y":2}}`, `{"a":{"y":2}}`},
		{"one level replaces the same name whole", `{"servers":{"s":{"x":1}}}`, `{"servers":{"s":{"y":2}}}`,
			`{"servers":{"s":{"y":2}}}`},
		{"two levels keep the other names", `{"folders":{"/a":{"x":1},"/b":{"z":3}}}`,
			`{"folders":{"/a":{"y":2}}}`, `{"folders":{"/a":{"x":1,"y":2},"/b":{"z":3}}}`},
		{"a kept name stays, a new one is set", `{"folders":{"/a":{"trusted":false}}}`,
			`{"folders":{"/a":{"trusted":true},"/b":{"trusted":true}}}`,
			`{"folders":{"/a":{"trusted":false},"/b":{"trusted":true}}}`},
		{"a broken part without Strict is replaced", `{"folders":[1]}`, `{"folders":{"/a":{}}}`, `{"folders":{"/a":{}}}`},
		{"a broken inner part is replaced", `{"folders":{"/a":7}}`, `{"folders":{"/a":{"y":2}}}`,
			`{"folders":{"/a":{"y":2}}}`},
		{"a key that is not there", `{"a":1}`, `{"servers":{"s":{}}}`, `{"a":1,"servers":{"s":{}}}`},
		{"numbers keep their digits", `{"n":12345678901234567890.10}`, `{"m":1}`, `{"n":12345678901234567890.10,"m":1}`},
	} {
		t.Run(c.name, func(t *testing.T) {
			out, err := servers.Join([]byte(c.old), []byte(c.add))
			if err != nil {
				t.Fatal(err)
			}
			if !same(t, out, []byte(c.want)) || out[len(out)-1] != '\n' {
				t.Fatalf("got %s", out)
			}
			again, err := servers.Join(out, []byte(c.add))
			if err != nil || string(again) != string(out) {
				t.Fatalf("a second join gives %s, %v", again, err)
			}
		})
	}
}

func TestJSONJoinRefusesABrokenFile(t *testing.T) {
	for _, old := range []string{"nope", "[1]", "null", `{"servers":[1]}`, `{"servers":null}`, `{"a":1`} {
		if out, err := servers.Join([]byte(old), []byte(`{"servers":{"s":{}}}`)); err == nil {
			t.Errorf("%s: joined to %s", old, out)
		}
	}
	if _, err := servers.Join([]byte(`{}`), []byte(`[1]`)); err == nil {
		t.Error("the host's data is not an object, and was taken")
	}
}

func TestJSONJoinOfAnEmptyFile(t *testing.T) {
	for _, old := range []string{"", " \n"} {
		out, err := servers.Join([]byte(old), []byte(`{"a":1}`))
		if err != nil || string(out) != `{"a":1}` {
			t.Errorf("%q: %s, %v", old, out, err)
		}
	}
}

func TestJSONKeepOldOnlyAdds(t *testing.T) {
	out, err := JSON{KeepOld: true}.Join([]byte(`{"a":false}`), []byte(`{"a":true,"b":1}`))
	if err != nil || !same(t, out, []byte(`{"a":false,"b":1}`)) {
		t.Fatalf("%s, %v", out, err)
	}
}

func TestBlockJoin(t *testing.T) {
	marks := Block{Start: "<!-- x -->", End: "<!-- /x -->"}
	const v1, v2 = "<!-- x -->\nv1\n<!-- /x -->", "<!-- x -->\nv2\n<!-- /x -->"
	for _, c := range []struct{ name, old, add, want string }{
		{"at the end", "notes", v1 + "\n", "notes\n" + v1 + "\n"},
		{"an empty file", "", v1 + "\n", v1 + "\n"},
		{"in its place", "a\n" + v1 + "\nb\n", v2 + "\n", "a\n" + v2 + "\nb\n"},
		{"the same block again", "a\n" + v2 + "\n", v2 + "\n", "a\n" + v2 + "\n"},
		{"a start with no end", "a\n<!-- x -->\nb", v2, "a\n<!-- x -->\nb\n" + v2 + "\n"},
		{"an end before the start", "<!-- /x -->\n<!-- x -->", v2, "<!-- /x -->\n<!-- x -->\n" + v2 + "\n"},
		{"new text without a block replaces the file", "a\n" + v1, "whole", "whole"},
		{"text beside the new block is left out", "a\n", "top\n" + v1 + "\nend", "a\n" + v1 + "\n"},
	} {
		if got := string(marks.Join([]byte(c.old), []byte(c.add))); got != c.want {
			t.Errorf("%s: got %q", c.name, got)
		}
	}
}

func same(t *testing.T, a, b []byte) bool {
	t.Helper()
	var x, y map[string]any
	if json.Unmarshal(a, &x) != nil || json.Unmarshal(b, &y) != nil {
		return false
	}
	return reflect.DeepEqual(x, y)
}
