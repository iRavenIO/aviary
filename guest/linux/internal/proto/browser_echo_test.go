package proto

import (
	"bytes"
	"reflect"
	"strings"
	"testing"
)

// The host numbers its inputs and actions ("n"), and the guest's focus
// report echoes one ("echo"). Both members are optional: 0 is left off the
// wire, so an older peer's message still reads, and a present 0 is refused.
func TestBrowserInputNumberAndFocusEcho(t *testing.T) {
	for _, m := range []Message{
		BrowserInput{Target: "A1B2", Kind: "mouse", Event: "mousePressed", X: 1, Y: 2, Button: "left", ClickCount: 1, N: 5},
		BrowserInput{Target: "A1B2", Kind: "text", Text: "a", N: 6},
		BrowserInput{Target: "A1B2", Kind: "key", Event: "keyDown", Key: "Tab", Code: "Tab", KeyCode: 9},
		BrowserAction{Kind: "navigate", Target: "A1B2", URL: "https://a.example/", N: 7},
		BrowserFocus{Target: "A1B2", Kind: "secret", Host: "a.example", Echo: 7},
		BrowserFocus{Target: "A1B2", Kind: "none"},
	} {
		b, err := MarshalBrowser(m)
		if err != nil {
			t.Fatalf("%#v: %v", m, err)
		}
		has := bytes.Contains(b, []byte(`"n":`)) || bytes.Contains(b, []byte(`"echo":`))
		zero := reflect.ValueOf(m).FieldByNameFunc(func(n string) bool { return n == "N" || n == "Echo" }).Int() == 0
		if has == zero {
			t.Fatalf("%#v: wire %s", m, b)
		}
		back, err := readOne(t, m, b)
		if err != nil || !reflect.DeepEqual(back, m) {
			t.Fatalf("%#v: back %#v, %v", m, back, err)
		}
	}
	// Negative: a number below 1 on the wire, or a negative one in a
	// message, is refused.
	for _, raw := range []string{
		`{"kind":"text","n":0,"target":"A1B2","text":"a","type":"browserInput"}`,
		`{"kind":"text","n":-1,"target":"A1B2","text":"a","type":"browserInput"}`,
		`{"downloadId":"","kind":"reload","n":0,"target":"A1B2","type":"browserAction","url":""}`,
	} {
		frame := append([]byte{0, 0, 0, byte(len(raw)), 1}, raw...)
		if _, err := NewHostBrowserReader(bytes.NewReader(frame)).Read(); err == nil ||
			!strings.Contains(err.Error(), "not 1 or more") {
			t.Fatalf("%s: %v", raw, err)
		}
	}
	if _, err := MarshalBrowser(BrowserInput{Target: "A1B2", Kind: "text", Text: "a", N: -1}); err == nil {
		t.Fatal("a negative n was sent")
	}
}

// The field token, the reason and dropped of a focus
// report, and the field and secret of a key, are optional and present only
// when set. Negative: empty or false forms, a reason on a field that is not
// secret, and a field on a mouse input are refused.
func TestBrowserFieldMembers(t *testing.T) {
	for _, m := range []Message{
		BrowserInput{Target: "A1B2", Kind: "text", Text: "a", N: 6, Field: "f1", Secret: true},
		BrowserInput{Target: "A1B2", Kind: "key", Event: "keyDown", Key: "a", Code: "KeyA", Text: "a", KeyCode: 65, Field: "f2"},
		BrowserFocus{Target: "A1B2", Kind: "secret", Host: "a.example", Echo: 7, Field: "f2", Reason: "sticky", Dropped: true},
	} {
		b, err := MarshalBrowser(m)
		if err != nil {
			t.Fatalf("%#v: %v", m, err)
		}
		back, err := readOne(t, m, b)
		if err != nil || !reflect.DeepEqual(back, m) {
			t.Fatalf("%#v: back %#v, %v", m, back, err)
		}
	}
	for _, m := range []Message{
		BrowserFocus{Target: "A1B2", Kind: "text", Reason: "type"},
		BrowserFocus{Target: "A1B2", Kind: "secret", Reason: "guess"},
		BrowserInput{Target: "A1B2", Kind: "mouse", Event: "mousePressed", Button: "left", Field: "f1"},
	} {
		if _, err := MarshalBrowser(m); err == nil {
			t.Fatalf("%#v was sent", m)
		}
	}
	for _, raw := range []string{
		`{"field":"","kind":"text","target":"A1B2","text":"a","type":"browserInput"}`,
		`{"kind":"text","secret":false,"target":"A1B2","text":"a","type":"browserInput"}`,
	} {
		frame := append([]byte{0, 0, 0, byte(len(raw)), 1}, raw...)
		if _, err := NewHostBrowserReader(bytes.NewReader(frame)).Read(); err == nil {
			t.Fatalf("%s was read", raw)
		}
	}
}
