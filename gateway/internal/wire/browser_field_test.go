package wire

import "testing"

// The field id and drop of set-browser-secret.
func TestSetBrowserSecretField(t *testing.T) {
	ok := []SetBrowserSecret{
		{Scope: "run-1", Site: "example.com", Fake: "abcDEF12", Secret: NewSecret([]byte("xyzQRS98")), Field: "a1-f"},
		{Scope: "run-1", Site: "example.com", Field: "a1", Drop: true},
		{Scope: "run-1", Site: "example.com", Fake: "4", Secret: NewSecret([]byte("1")), Field: "a1"},
		// Every printable special of the real value takes a special fake.
		{Scope: "run-1", Site: "example.com", Fake: "abc$`|{]", Secret: NewSecret([]byte("xyz\"\\ ~!")), Field: "a1"},
	}
	for i, m := range ok {
		if err := m.Validate(); err != nil {
			t.Errorf("ok %d: %v", i, err)
		}
	}
	bad := []SetBrowserSecret{
		{Scope: "run-1", Site: "example.com", Drop: true},
		{Scope: "run-1", Site: "example.com", Field: "A1", Fake: "abcDEF12", Secret: NewSecret([]byte("xyzQRS98"))},
		{Scope: "run-1", Site: "example.com", Field: "a1", Drop: true, Fake: "abcDEF12", Secret: NewSecret([]byte("xyzQRS98"))},
		{Scope: "run-1", Site: "example.com", Field: "a1", Basic: true, User: "u", Fake: "abcDEF12", Secret: NewSecret([]byte("xyzQRS98"))},
		// A fake may not hold a quote or a backslash; a short value needs a field.
		{Scope: "run-1", Site: "example.com", Field: "a1", Fake: "abcDEF1\"", Secret: NewSecret([]byte("xyzQRS9!"))},
		{Scope: "run-1", Site: "example.com", Fake: "abc", Secret: NewSecret([]byte("xyz"))},
	}
	for i, m := range bad {
		if err := m.Validate(); err == nil {
			t.Errorf("bad %d: taken", i)
		}
	}
	m := ok[0]
	raw, err := Encode(m)
	if err != nil {
		t.Fatal(err)
	}
	got, err := DecodeControl(raw)
	if err != nil {
		t.Fatal(err)
	}
	if g := got.(SetBrowserSecret); g.Field != "a1-f" || g.Drop {
		t.Errorf("round trip: %+v", g.Field)
	}
}
