package proto

import (
	"strings"
	"testing"
)

// The view members round-trip, and an older host's watch (none of
// them) still decodes.
func TestBrowserWatchViewRoundTrip(t *testing.T) {
	for _, m := range []BrowserWatch{
		{Target: "P1", MaxWidth: 1600, MaxHeight: 1000, ViewWidth: 800, ViewHeight: 500, Scale: 2},
		{Target: "P1", MaxWidth: 1600, MaxHeight: 1000},
	} {
		b, err := MarshalBrowser(m)
		if err != nil {
			t.Fatal(err)
		}
		got, err := readOne(t, m, b)
		if err != nil || got != m {
			t.Fatalf("%+v %v", got, err)
		}
	}
}

// Negative (VM boundary): a view out of range, or only part of it, is
// refused by the decoder.
func TestBrowserWatchViewRefused(t *testing.T) {
	base := `"type":"browserWatch","target":"P1","maxWidth":100,"maxHeight":100`
	for _, extra := range []string{
		`"viewWidth":800`,
		`"viewWidth":800,"viewHeight":500`,
		`"viewWidth":0,"viewHeight":500,"scale":1`,
		`"viewWidth":-800,"viewHeight":500,"scale":1`,
		`"viewWidth":31,"viewHeight":500,"scale":1`,
		`"viewWidth":4097,"viewHeight":500,"scale":1`,
		`"viewWidth":800,"viewHeight":99999999,"scale":1`,
		`"viewWidth":800,"viewHeight":500,"scale":0`,
		`"viewWidth":800,"viewHeight":500,"scale":4`,
		`"viewWidth":800.5,"viewHeight":500,"scale":1`,
		`"viewWidth":"800","viewHeight":500,"scale":1`,
	} {
		if _, err := DecodeHostBrowser([]byte("{" + base + "," + extra + "}")); err == nil {
			t.Fatalf("accepted %s", extra)
		}
	}
	if err := (BrowserWatch{Target: "P1", MaxWidth: 1, MaxHeight: 1, ViewWidth: 800}).Validate(); err == nil {
		t.Fatal("partial view validated")
	}
}

// startPageCases are shared with AviaryKit's BrowserViewMessageTests.swift: both sides must accept exactly the same set.
var startPageCases = map[string]bool{
	"about:blank":                            true,
	"https://iraven.io":                      true,
	"https://iraven.io/":                     true,
	"http://127.0.0.1:8080/a?b=c":            true,
	"https://a-b.example.com:443/p%20q#frag": true,
	"http://[::1]:8080/":                     true,
	"https://%41.com":                        false,
	"https://a%2e.com/":                      false,
	"https://a.example/%zz":                  false,
	"https://a.example/%4":                   false,
	"javascript:alert(1)":                    false,
	"file:///etc/passwd":                     false,
	"chrome://settings":                      false,
	"data:text/html,x":                       false,
	"--remote-debugging-port=9223":           false,
	"https://user:pw@a.example/":             false,
	"https://a.example/ b":                   false,
	"https://a.example/\n":                   false,
	"https:///nohost":                        false,
	"https://":                               false,
	"about:blank#x":                          false,
	"ftp://a.example/":                       false,
	"HTTPS://a.example/":                     false,
	"https://a.example:0/":                   false,
	"https://a.example:65536/":               false,
	"https://a.example:/":                    false,
	"https://[]/":                            false,
	"https://[::1]x/":                        false,
	"https://a_b.example/":                   false,
	"https://\u00e9.example/":                false,
	"":                                       false,
}

func TestStartPageCasesShared(t *testing.T) {
	for page, want := range startPageCases {
		if got := ValidStartPage(page); got != want {
			t.Errorf("ValidStartPage(%q) = %v, want %v", page, got, want)
		}
	}
	if ValidStartPage("https://a.example/" + strings.Repeat("a", BrowserURLBytes)) {
		t.Error("over-long page accepted")
	}
}

// A valid start page round-trips on restore.
func TestBrowserProfileStartPage(t *testing.T) {
	for page, ok := range startPageCases {
		if !ok {
			continue
		}
		m := BrowserProfile{Action: "restore", StartPage: page}
		b, err := MarshalBrowser(m)
		if err != nil {
			t.Fatal(page, err)
		}
		if got, err := readOne(t, m, b); err != nil || got != m {
			t.Fatalf("%q: %+v %v", page, got, err)
		}
	}
	if got, err := DecodeHostBrowser([]byte(`{"type":"browserProfile","action":"restore"}`)); err != nil ||
		got != (BrowserProfile{Action: "restore"}) {
		t.Fatalf("%+v %v", got, err)
	}
}

// Negative (VM boundary): a start page the grammar refuses never
// becomes Chromium's start page, and never ends the channel either: the
// restore goes on with a blank tab. A start page on save or off is refused.
func TestBrowserProfileStartPageRefused(t *testing.T) {
	for page, ok := range startPageCases {
		if ok || page == "" {
			continue
		}
		raw := `{"type":"browserProfile","action":"restore","startPage":` + jsonString(page) + `}`
		got, err := DecodeHostBrowser([]byte(raw))
		if err != nil || got != (BrowserProfile{Action: "restore", StartPage: "about:blank"}) {
			t.Fatalf("%q: %+v %v", page, got, err)
		}
		if _, err := MarshalBrowser(BrowserProfile{Action: "restore", StartPage: page}); err == nil {
			t.Fatalf("%q marshalled", page)
		}
	}
	if _, err := DecodeHostBrowser([]byte(`{"type":"browserProfile","action":"restore","startPage":""}`)); err == nil {
		t.Fatal("empty startPage accepted")
	}
	for _, action := range []string{"save", "off"} {
		raw := `{"type":"browserProfile","action":"` + action + `","startPage":"https://a.example/"}`
		if _, err := DecodeHostBrowser([]byte(raw)); err == nil {
			t.Fatalf("startPage accepted on %s", action)
		}
	}
}

func jsonString(s string) string {
	r := strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`)
	return `"` + r.Replace(s) + `"`
}
