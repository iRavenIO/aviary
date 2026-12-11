package proto

import (
	"reflect"
	"strings"
	"testing"
	"unicode/utf8"
)

const accessID = "0123456789abcdef0123456789abcdef"

func TestAccessFramesRoundTrip(t *testing.T) {
	req := AccessRequest{ID: accessID, Kind: "host", Target: "example.com", Port: 443, Reason: "docs"}
	out, err := Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"id":"` + accessID + `","kind":"host","port":443,"reason":"docs","target":"example.com","type":"accessRequest"}`
	if string(out) != want {
		t.Fatalf("encoded %s", out)
	}
	back, err := DecodeGuestControl(out)
	if err != nil || back != req {
		t.Fatalf("decoded %#v, %v", back, err)
	}
	ans := AccessAnswer{ID: accessID, Allowed: true}
	out, err = Marshal(ans)
	if err != nil {
		t.Fatal(err)
	}
	if string(out) != `{"allowed":true,"id":"`+accessID+`","type":"accessAnswer"}` {
		t.Fatalf("encoded %s", out)
	}
	if back, err := DecodeHostControl(out); err != nil || back != ans {
		t.Fatalf("decoded %#v, %v", back, err)
	}
	if ProtocolNumber != 9 {
		t.Fatalf("protocol %d", ProtocolNumber)
	}
}

// Negative: each frame is refused on the wrong channel, with a field
// missing, an unknown field or a bad value.
func TestAccessFramesRefuseBadValues(t *testing.T) {
	good := `"id":"` + accessID + `","kind":"host","target":"example.com","port":443,"reason":""`
	for _, s := range []string{
		`{"type":"accessRequest",` + strings.Replace(good, `"kind":"host"`, `"kind":"web"`, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `example.com`, `a\u0000b`, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `example.com`, `a\nb`, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `example.com`, ``, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `"port":443`, `"port":65536`, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `"reason":""`, `"reason":"a\tb"`, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, accessID, `a b`, 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `,"reason":""`, ``, 1) + `}`,
		`{"type":"accessRequest",` + good + `,"allowed":true}`,
		`{"type":"accessRequest",` + strings.Replace(good, `example.com`, strings.Repeat("a", AccessTargetBytes+1), 1) + `}`,
		`{"type":"accessRequest",` + strings.Replace(good, `"reason":""`, `"reason":"`+strings.Repeat("a", AccessReasonBytes+1)+`"`, 1) + `}`,
	} {
		if _, err := DecodeGuestControl([]byte(s)); err == nil {
			t.Errorf("taken: %s", s)
		}
	}
	for _, s := range []string{
		`{"type":"accessAnswer","id":"","allowed":true}`,
		`{"type":"accessAnswer","id":"a b","allowed":true}`,
		`{"type":"accessAnswer","id":"a","allowed":1}`,
		`{"type":"accessAnswer","id":"a"}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"target":"x"}`,
	} {
		if _, err := DecodeHostControl([]byte(s)); err == nil {
			t.Errorf("taken: %s", s)
		}
	}
	if _, err := DecodeHostControl([]byte(`{"type":"accessRequest",` + good + `}`)); err == nil {
		t.Error("accessRequest taken from the host")
	}
	if _, err := DecodeGuestControl([]byte(`{"type":"accessAnswer","id":"a","allowed":true}`)); err == nil {
		t.Error("accessAnswer taken from the guest")
	}
}

func TestDecodeAccessLine(t *testing.T) {
	a, err := DecodeAccessLine([]byte(`{"kind":"host","target":"example.com","port":443,"reason":"a\nb"}`))
	if err != nil || !reflect.DeepEqual(a, AccessLine{Kind: "host", Target: "example.com", Port: 443, Reason: "a b"}) {
		t.Fatalf("%#v, %v", a, err)
	}
	a, err = DecodeAccessLine([]byte(`{"target":"/data","kind":"folder"}`))
	if err != nil || !reflect.DeepEqual(a, AccessLine{Kind: "folder", Target: "/data"}) {
		t.Fatalf("%#v, %v", a, err)
	}
	if _, err := DecodeAccessLine([]byte(`{"kind":"host","target":"` + strings.Repeat("a", AccessInputBytes) + `"}`)); err == nil {
		t.Fatal("a line over the bound was taken")
	}
}

func TestCleanAccessReason(t *testing.T) {
	if got := CleanAccessReason("a\x00b\r\nc\u0085d e\x7f\tf"); got != "a b  c d e  f" {
		t.Fatalf("got %q", got)
	}
	if got := CleanAccessReason("a\xffb"); got != "a�b" {
		t.Fatalf("got %q", got)
	}
	long := CleanAccessReason(strings.Repeat("é", 400))
	if len(long) != AccessReasonBytes || !utf8.ValidString(long) || !strings.HasSuffix(long, AccessReasonCutMark) {
		t.Fatalf("%d bytes, valid %v", len(long), utf8.ValidString(long))
	}
	odd := CleanAccessReason("a" + strings.Repeat("é", 400))
	if len(odd) != AccessReasonBytes-1 || !utf8.ValidString(odd) {
		t.Fatalf("%d bytes, valid %v", len(odd), utf8.ValidString(odd))
	}
}
