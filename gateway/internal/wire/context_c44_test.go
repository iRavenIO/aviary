package wire

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"
)

// contextEventFixture is shared with the Swift side
// (daemon/aviaryd/Gateway/Tests/AviaryGatewayTests/ContextEventWireTests.swift).
const contextEventFixture = "../../../tests/fixtures/gateway/context-event.json"

func goodContext(f func(*Event)) Event {
	e := Event{Ts: 1, Kind: EventKindContext, Origin: EventOriginResponse, Status: EventStatusOK, Summary: "m",
		Attrs: Attrs{
			Strings: map[string]string{"model": "m", AttrRequestClass: "subagent"},
			Ints:    map[string]int64{"contextWindow": 200000, AttrMCPToolDefsBytes: 300},
		},
		MCPServers: []MCPServer{{Server: "github", Tools: 2, Bytes: 200}, {Server: "other", Tools: 1, Bytes: 100}},
	}
	if f != nil {
		f(&e)
	}
	return e
}

func TestContextEventFixture(t *testing.T) {
	want, err := os.ReadFile(contextEventFixture)
	if err != nil {
		t.Fatal(err)
	}
	got, err := Encode(goodContext(nil))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, bytes.TrimRight(want, "\n")) {
		t.Fatalf("fixture differs\n got %s\nwant %s", got, want)
	}
	m, err := DecodeRecord(got)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(m, goodContext(nil)) {
		t.Fatalf("round trip %+v", m)
	}
	// An older event without the keys still decodes.
	old := goodContext(func(e *Event) { e.MCPServers = nil; delete(e.Attrs.Strings, AttrRequestClass) })
	b, err := Encode(old)
	if err != nil || strings.Contains(string(b), "mcpServers") || strings.Contains(string(b), AttrRequestClass) {
		t.Fatalf("old event %s %v", b, err)
	}
	if _, err := DecodeRecord(b); err != nil {
		t.Fatal(err)
	}
}

// Security: every bound of the class and the groups is refused on encode and
// on decode.
func TestContextEventC44Refusals(t *testing.T) {
	many := make([]MCPServer, MaxMCPServers+1)
	for i := range many {
		many[i] = MCPServer{Server: fmt.Sprintf("s%d", i), Tools: 1, Bytes: 1}
	}
	set := func(list []MCPServer, sum int64) func(*Event) {
		return func(e *Event) { e.MCPServers = list; e.Attrs.Ints[AttrMCPToolDefsBytes] = sum }
	}
	cases := map[string]func(*Event){
		"class unknown":       func(e *Event) { e.Attrs.Strings[AttrRequestClass] = "sidechain" },
		"class upper case":    func(e *Event) { e.Attrs.Strings[AttrRequestClass] = "Main" },
		"class with space":    func(e *Event) { e.Attrs.Strings[AttrRequestClass] = "main " },
		"class 1 kB":          func(e *Event) { e.Attrs.Strings[AttrRequestClass] = strings.Repeat("m", 1000) },
		"class a number":      func(e *Event) { delete(e.Attrs.Strings, AttrRequestClass); e.Attrs.Ints[AttrRequestClass] = 1 },
		"33 groups":           set(many, int64(len(many))),
		"empty list":          set([]MCPServer{}, 0),
		"name empty":          set([]MCPServer{{Server: "", Tools: 1, Bytes: 1}}, 1),
		"name control":        set([]MCPServer{{Server: "a\x01b", Tools: 1, Bytes: 1}}, 1),
		"name non-ASCII":      set([]MCPServer{{Server: "alphä", Tools: 1, Bytes: 1}}, 1),
		"name space":          set([]MCPServer{{Server: "a b", Tools: 1, Bytes: 1}}, 1),
		"name 65":             set([]MCPServer{{Server: strings.Repeat("a", 65), Tools: 1, Bytes: 1}}, 1),
		"duplicate name":      set([]MCPServer{{Server: "a", Tools: 1, Bytes: 1}, {Server: "a", Tools: 1, Bytes: 1}}, 2),
		"zero tools":          set([]MCPServer{{Server: "a", Tools: 0, Bytes: 1}}, 1),
		"negative tools":      set([]MCPServer{{Server: "a", Tools: -1, Bytes: 1}}, 1),
		"negative bytes":      set([]MCPServer{{Server: "a", Tools: 1, Bytes: -1}}, 0),
		"sum differs":         set([]MCPServer{{Server: "a", Tools: 1, Bytes: 1}}, 2),
		"sum overflows":       set([]MCPServer{{Server: "a", Tools: 1, Bytes: maxInt64}, {Server: "b", Tools: 1, Bytes: 2}}, 1),
		"no size key":         func(e *Event) { delete(e.Attrs.Ints, AttrMCPToolDefsBytes) },
		"not a context event": func(e *Event) { e.Kind = EventKindUser },
	}
	if _, err := DecodeRecord(rawEncode(t, goodContext(nil))); err != nil {
		t.Fatalf("good control: %v", err)
	}
	for name, f := range cases {
		t.Run(name, func(t *testing.T) {
			e := goodContext(f)
			if _, err := Encode(e); err == nil {
				t.Errorf("encoded")
			}
			// The same body on the wire, written around Validate.
			raw := rawEncode(t, e)
			if _, err := DecodeRecord(raw); err == nil {
				t.Errorf("decoded %s", raw)
			}
		})
	}
	// Strict shapes of the list on the wire.
	body := func(list string) []byte {
		return []byte(`{"version":1,"type":"event","body":{"ts":1,"kind":"context","origin":"response","status":"ok","summary":"m",` +
			`"attrs":{"mcpToolDefsBytes":1},"mcpServers":` + list + `}}`)
	}
	if _, err := DecodeRecord(body(`[{"server":"a","tools":1,"bytes":1}]`)); err != nil {
		t.Fatalf("good control: %v", err)
	}
	for _, list := range []string{
		`null`, `{}`, `[null]`, `["a"]`, `[{"server":"a","tools":1}]`,
		`[{"server":"a","tools":1,"bytes":1,"tool":"x"}]`, `[{"server":"a","tools":1.5,"bytes":1}]`,
		`[{"server":"a","tools":"1","bytes":1}]`, `[{"server":"a","server":"b","tools":1,"bytes":1}]`,
	} {
		if _, err := DecodeRecord(body(list)); err == nil {
			t.Errorf("decoded %s", list)
		}
	}
}

// rawEncode writes the envelope of e without Validate.
func rawEncode(t *testing.T, e Event) []byte {
	t.Helper()
	var b strings.Builder
	q := func(s string) string {
		out, err := json.Marshal(s)
		if err != nil {
			t.Fatal(err)
		}
		return string(out)
	}
	fmt.Fprintf(&b, `{"version":1,"type":"event","body":{"ts":%d,"kind":%s,"origin":%s,"status":%s,"summary":%s,"attrs":{`,
		e.Ts, q(e.Kind), q(e.Origin), q(e.Status), q(e.Summary))
	first := true
	sep := func() {
		if !first {
			b.WriteString(",")
		}
		first = false
	}
	for k, v := range e.Attrs.Strings {
		sep()
		fmt.Fprintf(&b, "%s:%s", q(k), q(v))
	}
	for k, v := range e.Attrs.Ints {
		sep()
		fmt.Fprintf(&b, "%s:%d", q(k), v)
	}
	b.WriteString("}")
	if e.MCPServers != nil {
		b.WriteString(`,"mcpServers":[`)
		for i, g := range e.MCPServers {
			if i > 0 {
				b.WriteString(",")
			}
			fmt.Fprintf(&b, `{"server":%s,"tools":%d,"bytes":%d}`, q(g.Server), g.Tools, g.Bytes)
		}
		b.WriteString("]")
	}
	b.WriteString("}}")
	return []byte(b.String())
}
