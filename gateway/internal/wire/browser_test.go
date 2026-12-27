package wire

import (
	"errors"
	"strings"
	"testing"
)

// Negative: browser frames out of form are refused, and neither the error
// nor any printed form holds the real value.
func TestBrowserFramesRefuseBadForms(t *testing.T) {
	ph := "avs_" + strings.Repeat("a1B2", 8)
	sec := func() Secret { return NewSecret([]byte(marker)) }
	bad := []Message{
		SetBrowserSecret{Scope: "run-", Site: "example.com", Fake: "ABCDEFGHIJ-abcdefghi", Secret: sec()},
		SetBrowserSecret{Scope: "project-XYZ", Site: "example.com", Fake: "ABCDEFGHIJ-abcdefghi", Secret: sec()},
		SetBrowserSecret{Scope: "all", Site: "*.example.com", Fake: "ABCDEFGHIJ-abcdefghi", Secret: sec()},
		SetBrowserSecret{Scope: "all", Site: "example.com", Fake: "abcdefghij-abcdefghi", Secret: sec()},
		SetBrowserSecret{Scope: "all", Site: "example.com", Fake: marker, Secret: sec()},
		SetBrowserSecret{Scope: "all", Site: "example.com", Fake: "Ab1-Ab1", Secret: NewSecret([]byte("Xy9!Xy9"))},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: "avs_short", Value: sec()}}},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{{Site: "example.com", Host: "example.com", Name: "s;d", Placeholder: ph, Value: sec()}}},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph, Value: NewSecret([]byte("a;b"))}}},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph, Value: NewSecret([]byte(ph))}}},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{
			{Site: "example.com", Host: "example.com", Name: "a", Placeholder: ph, Value: sec()},
			{Site: "example.com", Host: "example.com", Name: "b", Placeholder: ph, Value: sec()},
		}},
		// A record with no value is a removal, but still needs a placeholder.
		BrowserCookieSeen{Scope: "all", BrowserCookie: BrowserCookie{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: "avs_short"}},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph, Value: NewSecret([]byte("short"))}}},
		BrowserCookies{Scope: "all", Items: []BrowserCookie{{Site: "example.com", Name: "sid", Placeholder: ph, Value: sec()}}},
		// A clear names a real scope and plain hosts only.
		ClearBrowserScope{Scope: "project-XYZ"},
		ClearBrowserScope{Scope: "all", Sites: []string{"*.example.com"}},
		ClearBrowserScope{Scope: "all", Sites: []string{""}},
	}
	for i, m := range bad {
		_, err := Encode(m)
		if !errors.Is(err, ErrInvalid) {
			t.Errorf("message %d (%s): %v", i, m.Type(), err)
			continue
		}
		if strings.Contains(err.Error(), marker) {
			t.Errorf("message %d: the value is in the error", i)
		}
	}
}

func TestFakeShape(t *testing.T) {
	if !CheckFakeShape("aB3-_.~x", "zQ9!@#$y") {
		t.Fatal("a fake of the right shape refused")
	}
	for _, c := range [][2]string{
		{"aB3-_.~", "zQ9!@#$y"},   // shorter
		{"AB3-_.~x", "zQ9!@#$y"},  // upper for lower
		{"aB3a_.~x", "zQ9!@#$y"},  // letter for a symbol
		{"aB3-_.\"x", "zQ9!@#$y"}, // a quote is not a fake character
	} {
		if CheckFakeShape(c[0], c[1]) {
			t.Errorf("fake %q taken", c[0])
		}
	}
}

// A browser-cookie-seen record with no value is a removal.
func TestBrowserCookieSeenRemoval(t *testing.T) {
	ph := "avs_" + strings.Repeat("A1b2", 8)
	m := BrowserCookieSeen{Scope: "all", BrowserCookie: BrowserCookie{Site: "example.com", Host: "example.com", Name: "sid", Placeholder: ph}}
	if err := m.Validate(); err != nil {
		t.Fatal(err)
	}
}
