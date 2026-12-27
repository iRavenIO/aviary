package wire

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"strings"
	"testing"
)

func goodEvent(f func(*Event)) Message {
	e := Event{Ts: 1, Kind: EventKindUser, Origin: EventOriginRequest, Status: EventStatusOK, Summary: "hi"}
	if f != nil {
		f(&e)
	}
	return e
}

func goodCapture(f func(*Capture)) Message {
	c := Capture{Version: CaptureVersion, Exchange: 1, Part: CapturePartRequestBody, Seq: 0, Data: []byte("x")}
	if f != nil {
		f(&c)
	}
	return c
}

// ev builds an event body with one replaced or extra part.
func evBody(extra string) string {
	return `{"ts":1,"kind":"user","origin":"request","status":"ok","summary":"hi"` + extra + `}`
}

func capBody(data string) string {
	return `{"version":2,"exchange":1,"part":"request-body","seq":0,"data":` + data + `,"last":false,"cut":false}`
}

func TestEventAndCaptureEncodeRefusals(t *testing.T) {
	attrs := func(a Attrs) Message { return goodEvent(func(e *Event) { e.Attrs = a }) }
	many := map[string]string{}
	for i := 0; i < MaxEventAttrs+1; i++ {
		many[fmt.Sprintf("k%d", i)] = "v"
	}
	cases := map[string]Message{
		"event kind unknown":         goodEvent(func(e *Event) { e.Kind = "note" }),
		"event origin unknown":       goodEvent(func(e *Event) { e.Origin = "both" }),
		"event status unknown":       goodEvent(func(e *Event) { e.Status = "done" }),
		"event ts zero":              goodEvent(func(e *Event) { e.Ts = 0 }),
		"event summary empty":        goodEvent(func(e *Event) { e.Summary = "" }),
		"summary one rune over":      goodEvent(func(e *Event) { e.Summary = strings.Repeat("é", MaxEventSummaryRunes+1) }),
		"summary invalid UTF-8":      goodEvent(func(e *Event) { e.Summary = "a\xffb" }),
		"summary newline":            goodEvent(func(e *Event) { e.Summary = "a\nb" }),
		"summary NUL":                goodEvent(func(e *Event) { e.Summary = "a\x00" }),
		"text one byte over":         goodEvent(func(e *Event) { e.Text = strings.Repeat("a", MaxEventTextBytes+1) }),
		"text invalid UTF-8":         goodEvent(func(e *Event) { e.Text = "a\xc3" }),
		"toolUseId control":          goodEvent(func(e *Event) { e.ToolUseID = "toolu\n1" }),
		"toolUseId non-ASCII":        goodEvent(func(e *Event) { e.ToolUseID = "toolué" }),
		"toolUseId too long":         goodEvent(func(e *Event) { e.ToolUseID = strings.Repeat("a", MaxToolUseIDBytes+1) }),
		"33 attrs":                   attrs(Attrs{Strings: many}),
		"attr key bad":               attrs(Attrs{Strings: map[string]string{"a-b": "v"}}),
		"attr key empty":             attrs(Attrs{Strings: map[string]string{"": "v"}}),
		"attr key 65 bytes":          attrs(Attrs{Strings: map[string]string{strings.Repeat("a", 65): "v"}}),
		"attr value one byte over":   attrs(Attrs{Strings: map[string]string{"a": strings.Repeat("a", MaxAttrValueBytes+1)}}),
		"attr number negative":       attrs(Attrs{Ints: map[string]int64{"a": -1}}),
		"attr key in both maps":      attrs(Attrs{Strings: map[string]string{"a": "v"}, Ints: map[string]int64{"a": 1}}),
		"capture exchange zero":      goodCapture(func(c *Capture) { c.Exchange = 0 }),
		"capture part unknown":       goodCapture(func(c *Capture) { c.Part = "trailers" }),
		"capture seq 2^53":           goodCapture(func(c *Capture) { c.Seq = MaxSafeInteger + 1 }),
		"capture version 1":          goodCapture(func(c *Capture) { c.Version = 1 }),
		"capture version 0":          goodCapture(func(c *Capture) { c.Version = 0 }),
		"capture last no digest":     goodCapture(func(c *Capture) { c.Last = true; c.Size = 1 }),
		"capture digest upper case":  goodCapture(func(c *Capture) { c.Last = true; c.Size = 1; c.SHA384 = strings.Repeat("A", 96) }),
		"capture digest short":       goodCapture(func(c *Capture) { c.Last = true; c.Size = 1; c.SHA384 = strings.Repeat("a", 95) }),
		"capture digest not last":    goodCapture(func(c *Capture) { c.SHA384 = strings.Repeat("a", 96) }),
		"capture size not last":      goodCapture(func(c *Capture) { c.Size = 1 }),
		"capture size under chunk":   goodCapture(func(c *Capture) { c.Last = true; c.Data = []byte("xy"); c.Size = 1; c.SHA384 = strings.Repeat("a", 96) }),
		"capture size 2^53":          goodCapture(func(c *Capture) { c.Last = true; c.Size = MaxSafeInteger + 1; c.SHA384 = strings.Repeat("a", 96) }),
		"capture data one byte over": goodCapture(func(c *Capture) { c.Data = make([]byte, MaxCaptureChunkBytes+1) }),
		"capture empty not last":     goodCapture(func(c *Capture) { c.Data = nil }),
		"exchange captureKey 2^53":   Exchange{ID: 1, ConnectionID: 1, Ts: 1, Method: "GET", Host: "a.example", Path: "/", Decision: DecisionAllowed, CaptureKey: MaxSafeInteger + 1},
	}
	for name, m := range cases {
		if _, err := Encode(m); !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: got %v, want ErrInvalid", name, err)
		}
	}
	// Limits are inclusive.
	for name, m := range map[string]Message{
		"summary 200 runes": goodEvent(func(e *Event) { e.Summary = strings.Repeat("é", MaxEventSummaryRunes) }),
		"text 64 KiB":       goodEvent(func(e *Event) { e.Text = strings.Repeat("a", MaxEventTextBytes) }),
		"32 attrs": goodEvent(func(e *Event) {
			e.Attrs.Ints = map[string]int64{}
			for i := 0; i < MaxEventAttrs; i++ {
				e.Attrs.Ints[fmt.Sprintf("k%d", i)] = 1
			}
		}),
		"seq 64":     goodCapture(func(c *Capture) { c.Seq = 64 }),
		"seq 2^53-1": goodCapture(func(c *Capture) { c.Seq = MaxSafeInteger }),
		"empty end":  goodCapture(func(c *Capture) { c.Data = nil; c.Last = true; c.SHA384 = strings.Repeat("0", 96) }),
		"big end":    goodCapture(func(c *Capture) { c.Last = true; c.Size = 1 << 40; c.SHA384 = strings.Repeat("f", 96) }),
	} {
		if _, err := Encode(m); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestEventAndCaptureDecodeRefusals(t *testing.T) {
	b64 := func(n int) string { return `"` + base64.StdEncoding.EncodeToString(make([]byte, n)) + `"` }
	cases := map[string][2]string{
		"event unknown field":          {"event", evBody(`,"extra":1`)},
		"event duplicate key":          {"event", evBody(`,"ts":2`)},
		"event missing summary":        {"event", `{"ts":1,"kind":"user","origin":"request","status":"ok"}`},
		"event kind unknown":           {"event", strings.Replace(evBody(""), `"user"`, `"note"`, 1)},
		"event origin unknown":         {"event", strings.Replace(evBody(""), `"request"`, `"both"`, 1)},
		"event status unknown":         {"event", strings.Replace(evBody(""), `"ok"`, `"done"`, 1)},
		"event ts string":              {"event", strings.Replace(evBody(""), `"ts":1`, `"ts":"1"`, 1)},
		"summary invalid UTF-8":        {"event", "{\"ts\":1,\"kind\":\"user\",\"origin\":\"request\",\"status\":\"ok\",\"summary\":\"a\xffb\"}"},
		"summary control escape":       {"event", strings.Replace(evBody(""), `"hi"`, `"a\u0000b"`, 1)},
		"summary 201 runes":            {"event", strings.Replace(evBody(""), `"hi"`, `"`+strings.Repeat("é", 201)+`"`, 1)},
		"text invalid UTF-8":           {"event", evBody(",\"text\":\"a\xc3\"")},
		"text one byte over":           {"event", evBody(`,"text":"` + strings.Repeat("a", MaxEventTextBytes+1) + `"`)},
		"text null":                    {"event", evBody(`,"text":null`)},
		"toolUseId control":            {"event", evBody(`,"toolUseId":"a\u0001"`)},
		"attrs value negative":         {"event", evBody(`,"attrs":{"a":-1}`)},
		"attrs value negative zero":    {"event", evBody(`,"attrs":{"a":-0}`)},
		"attrs value fraction":         {"event", evBody(`,"attrs":{"a":1.5}`)},
		"attrs value exponent":         {"event", evBody(`,"attrs":{"a":1e3}`)},
		"attrs value over int64":       {"event", evBody(`,"attrs":{"a":9223372036854775808}`)},
		"attrs value object":           {"event", evBody(`,"attrs":{"a":{"b":1}}`)},
		"attrs value array":            {"event", evBody(`,"attrs":{"a":[1]}`)},
		"attrs value null":             {"event", evBody(`,"attrs":{"a":null}`)},
		"attrs value bool":             {"event", evBody(`,"attrs":{"a":true}`)},
		"attrs value one byte over":    {"event", evBody(`,"attrs":{"a":"` + strings.Repeat("a", MaxAttrValueBytes+1) + `"}`)},
		"attrs key bad":                {"event", evBody(`,"attrs":{"a b":"v"}`)},
		"attrs key empty":              {"event", evBody(`,"attrs":{"":"v"}`)},
		"attrs key 65 bytes":           {"event", evBody(`,"attrs":{"` + strings.Repeat("a", 65) + `":"v"}`)},
		"attrs duplicate key same":     {"event", evBody(`,"attrs":{"a":"x","a":"y"}`)},
		"attrs duplicate key mixed":    {"event", evBody(`,"attrs":{"a":"x","a":1}`)},
		"attrs an array":               {"event", evBody(`,"attrs":[]`)},
		"attrs null":                   {"event", evBody(`,"attrs":null`)},
		"attrs 33 entries":             {"event", evBody(`,"attrs":{` + attrEntries(33) + `}`)},
		"capture unknown field":        {"capture", strings.Replace(capBody(`"eA=="`), `"cut"`, `"x":1,"cut"`, 1)},
		"capture duplicate key":        {"capture", strings.Replace(capBody(`"eA=="`), `"seq":0`, `"seq":0,"seq":1`, 1)},
		"capture exchange 0":           {"capture", strings.Replace(capBody(`"eA=="`), `"exchange":1`, `"exchange":0`, 1)},
		"capture exchange negative":    {"capture", strings.Replace(capBody(`"eA=="`), `"exchange":1`, `"exchange":-1`, 1)},
		"capture part unknown":         {"capture", strings.Replace(capBody(`"eA=="`), `request-body`, `trailers`, 1)},
		"capture seq 2^53":             {"capture", strings.Replace(capBody(`"eA=="`), `"seq":0`, `"seq":9007199254740992`, 1)},
		"capture seq negative":         {"capture", strings.Replace(capBody(`"eA=="`), `"seq":0`, `"seq":-1`, 1)},
		"capture version 1":            {"capture", strings.Replace(capBody(`"eA=="`), `"version":2`, `"version":1`, 1)},
		"capture version missing":      {"capture", strings.Replace(capBody(`"eA=="`), `"version":2,`, ``, 1)},
		"capture old form seq 0":       {"capture", `{"exchange":1,"part":"request-body","seq":0,"data":"eA==","last":false,"cut":false}`},
		"capture last no digest":       {"capture", strings.Replace(capBody(`"eA=="`), `"last":false`, `"last":true,"size":1`, 1)},
		"capture digest not hex":       {"capture", strings.Replace(capBody(`"eA=="`), `"last":false`, `"last":true,"size":1,"sha384":"`+strings.Repeat("g", 96)+`"`, 1)},
		"capture digest not last":      {"capture", strings.Replace(capBody(`"eA=="`), `"cut":false`, `"cut":false,"sha384":"`+strings.Repeat("a", 96)+`"`, 1)},
		"capture size negative":        {"capture", strings.Replace(capBody(`"eA=="`), `"last":false`, `"last":true,"size":-1,"sha384":"`+strings.Repeat("a", 96)+`"`, 1)},
		"capture data not base64":      {"capture", capBody(`"!!!!"`)},
		"capture data url alphabet":    {"capture", capBody(`"_-__"`)},
		"capture data no padding":      {"capture", capBody(`"eA"`)},
		"capture data stray bits":      {"capture", capBody(`"eB=="`)},
		"capture data with newline":    {"capture", capBody(`"eA\n=="`)},
		"capture data a number":        {"capture", capBody(`1`)},
		"capture data an array":        {"capture", capBody(`[1]`)},
		"capture data null":            {"capture", capBody(`null`)},
		"capture data one byte over":   {"capture", capBody(b64(MaxCaptureChunkBytes + 1))},
		"capture empty not last":       {"capture", capBody(`""`)},
		"capture missing last":         {"capture", `{"exchange":1,"part":"request-body","seq":0,"data":"eA==","cut":false}`},
		"capture last as number":       {"capture", strings.Replace(capBody(`"eA=="`), `"last":false`, `"last":0`, 1)},
		"exchange captureKey negative": {"exchange", `{"id":1,"connectionId":1,"ts":1,"method":"GET","host":"a.example","path":"/","bytesUp":0,"bytesDown":0,"decision":"allowed","captureKey":-1}`},
		"exchange captureKey 2^53":     {"exchange", `{"id":1,"connectionId":1,"ts":1,"method":"GET","host":"a.example","path":"/","bytesUp":0,"bytesDown":0,"decision":"allowed","captureKey":9007199254740992}`},
	}
	for name, c := range cases {
		if _, err := DecodeRecord(frameOf(c[0], c[1])); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// A chunk of the exact limit is accepted, and so are the good forms.
	for name, c := range map[string][2]string{
		"event":          {"event", evBody(`,"attrs":{"a":"x","b":0,"c":9223372036854775807}`)},
		"capture full":   {"capture", capBody(b64(MaxCaptureChunkBytes))},
		"capture bytes":  {"capture", capBody(`"AP8="`)},
		"capture empty":  {"capture", strings.Replace(capBody(`""`), `"last":false`, `"last":true,"size":0,"sha384":"`+strings.Repeat("0", 96)+`"`, 1)},
		"capture end":    {"capture", strings.Replace(capBody(`"eA=="`), `"last":false`, `"last":true,"size":70000,"sha384":"`+strings.Repeat("ab", 48)+`"`, 1)},
		"capture seq 64": {"capture", strings.Replace(capBody(`"eA=="`), `"seq":0`, `"seq":64`, 1)},
		"exchange":       {"exchange", `{"id":1,"connectionId":1,"ts":1,"method":"GET","host":"a.example","path":"/","bytesUp":0,"bytesDown":0,"decision":"allowed","captureKey":5}`},
		"attrs empty":    {"event", evBody(`,"attrs":{}`)},
		"toolUseId text": {"event", evBody(`,"toolUseId":"toolu_01A"`)},
	} {
		if _, err := DecodeRecord(frameOf(c[0], c[1])); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func attrEntries(n int) string {
	parts := make([]string, n)
	for i := range parts {
		parts[i] = fmt.Sprintf(`"k%d":"v"`, i)
	}
	return strings.Join(parts, ",")
}

func TestEventAndCaptureAreRecordsOnly(t *testing.T) {
	for _, c := range [][2]string{{"event", evBody("")}, {"capture", capBody(`"eA=="`)}} {
		if _, err := DecodeControl(frameOf(c[0], c[1])); !errors.Is(err, ErrWrongChannel) {
			t.Errorf("%s on the control channel: %v", c[0], err)
		}
	}
}

func TestFullCaptureChunkFitsOneFrame(t *testing.T) {
	data := bytes.Repeat([]byte{0xff}, MaxCaptureChunkBytes)
	m := Capture{Version: CaptureVersion, Exchange: MaxSafeInteger, Part: CapturePartResponseBody, Seq: MaxSafeInteger, Data: data, Last: true, Cut: true,
		Size: MaxSafeInteger, SHA384: strings.Repeat("f", CaptureDigestHexBytes)}
	p, err := Encode(m)
	if err != nil {
		t.Fatalf("full chunk does not encode: %v", err)
	}
	if len(p) > MaxFrameBytes {
		t.Fatalf("payload %d over the frame limit", len(p))
	}
	var buf bytes.Buffer
	if err := WriteMessage(NewWriter(&buf), m); err != nil {
		t.Fatal(err)
	}
	got, err := ReadMessage(NewReader(&buf), RecordChannel)
	if err != nil {
		t.Fatal(err)
	}
	if c := got.(Capture); !bytes.Equal(c.Data, data) || c.Seq != MaxSafeInteger || !c.Cut || !c.Last || c.Size != MaxSafeInteger || c.SHA384 != m.SHA384 {
		t.Fatal("chunk changed on the wire")
	}
}

func TestEventAttrsKeepTypesApart(t *testing.T) {
	m, err := DecodeRecord(frameOf("event", evBody(`,"attrs":{"s":"1","n":1}`)))
	if err != nil {
		t.Fatal(err)
	}
	a := m.(Event).Attrs
	if a.Strings["s"] != "1" || a.Ints["n"] != 1 || a.Len() != 2 {
		t.Fatalf("attrs: %+v", a)
	}
}
