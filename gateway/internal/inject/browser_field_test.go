package inject

import (
	"fmt"
	"io"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// A password typed into a page one keystroke at a time.
// Each frame for a field replaces the field's earlier fake.

func fieldFrame(site, field, fake, real string) wire.SetBrowserSecret {
	return wire.SetBrowserSecret{Scope: brScope, Site: site, Fake: fake, Secret: wire.NewSecret([]byte(real)), Field: field}
}

func swapForm(s *Server, site, body string) string {
	var carried []realPair
	return string(s.browserSwapBody([]byte(body), site, "application/x-www-form-urlencoded", &carried))
}

// Negative: an older prefix fake of a field is not swapped once the field
// has a longer one; only the current fake is.
func TestBrowserFieldOldPrefixNotSwapped(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("www.example.com", "f1", "qwerTYUI", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=abcdEFGH" {
		t.Fatalf("first prefix: %q", got)
	}
	if err := s.browser.setSecret(fieldFrame("www.example.com", "f1", "qwerTYUI7", "abcdEFGH1")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=qwerTYUI" {
		t.Errorf("old prefix swapped: %q", got)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI7"); got != "p=abcdEFGH1" {
		t.Errorf("current fake: %q", got)
	}
	live := 0
	for _, f := range s.browser.fakes["example.com"] {
		if !f.maskOnly {
			live++
		}
	}
	if live != 1 {
		t.Errorf("fakes that swap: %d", live)
	}
	// Another field keeps its own fake.
	if err := s.browser.setSecret(fieldFrame("www.example.com", "f2", "zxcvBNMA", "ponmLKJI")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI7&q=zxcvBNMA"); got != "p=abcdEFGH1&q=ponmLKJI" {
		t.Errorf("two fields: %q", got)
	}
}

// Negative: a drop frame (the field became shorter than 8) removes the
// field's fake, so it is no longer swapped.
func TestBrowserFieldDrop(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "f1", "qwerTYUI", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	if err := s.browser.setSecret(wire.SetBrowserSecret{Scope: brScope, Site: "example.com", Field: "f1", Drop: true}); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=qwerTYUI" {
		t.Errorf("dropped fake swapped: %q", got)
	}
	// The dropped value stays for masking only.
	for _, f := range s.browser.fakes["example.com"] {
		if !f.maskOnly {
			t.Errorf("a dropped fake can still swap: %+v", f.field)
		}
	}
}

// A field that moves to another site loses its fake on the first site.
// Negative: the fake sent to another site goes out unchanged.
func TestBrowserFieldOtherSiteUnchanged(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "f1", "qwerTYUI", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "other.org", "p=qwerTYUI"); got != "p=qwerTYUI" {
		t.Errorf("other site swapped: %q", got)
	}
	if err := s.browser.setSecret(fieldFrame("other.org", "f1", "asdfGHJK", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=qwerTYUI" {
		t.Errorf("first site still swapped: %q", got)
	}
}

// A fake with special characters is found in a form body however the
// browser encoded it.
func TestBrowserFieldSpecialFakeEncoded(t *testing.T) {
	s := &Server{}
	fake, real := "ab!d~F&H(", "xy#z.Q=R?"
	if err := s.browser.setSecret(fieldFrame("example.com", "f1", fake, real)); err != nil {
		t.Fatal(err)
	}
	want := "p=" + url.QueryEscape(real)
	for _, body := range []string{"p=" + url.QueryEscape(fake), "p=ab%21d%7EF%26H%28", "p=ab!d~F%26H("} {
		if got := swapForm(s, "example.com", body); got != want {
			t.Errorf("%q: got %q", body, got)
		}
	}
	// A value that only holds the fake inside it stays.
	if got := swapForm(s, "example.com", "p=x"+url.QueryEscape(fake)); strings.Contains(got, url.QueryEscape(real)) {
		t.Errorf("inside a longer value swapped: %q", got)
	}
}

// A short value (a 3-digit CVC) is swapped only as
// a whole form field, multipart part or JSON string; never inside a longer
// text, never in a text/plain body, and not for another site.
func TestBrowserFieldShortValueWholeOnly(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "cvc", "481", "123")); err != nil {
		t.Fatal(err)
	}
	swap := func(site, kind, body string) string {
		// a short binding swaps once; the app sends it again.
		if err := s.browser.setSecret(fieldFrame("example.com", "cvc", "481", "123")); err != nil {
			t.Fatal(err)
		}
		var carried []realPair
		out := string(s.browserSwapBody([]byte(body), site, kind, &carried))
		if len(carried) != 0 {
			t.Errorf("a short real value is carried for masking: %d", len(carried))
		}
		return out
	}
	form, js, mp := "application/x-www-form-urlencoded", "application/json", "multipart/form-data"
	cases := []struct{ site, kind, body, want string }{
		{"example.com", form, "cvc=481&n=1", "cvc=123&n=1"},
		{"example.com", js, `{"cvc":"481"}`, `{"cvc":"123"}`},
		{"example.com", mp, "--x\r\n\r\n481\r\n--x--", "--x\r\n\r\n123\r\n--x--"},
		{"example.com", form, "note=a481b&n=4810", "note=a481b&n=4810"},
		{"example.com", js, `{"n":"card 481","m":4812}`, `{"n":"card 481","m":4812}`},
		{"example.com", "text/plain", "cvc=481\r\n", "cvc=481\r\n"},
		{"other.org", form, "cvc=481", "cvc=481"},
		{"other.org", js, `{"cvc":"481"}`, `{"cvc":"481"}`},
	}
	for _, c := range cases {
		if got := swap(c.site, c.kind, c.body); got != c.want {
			t.Errorf("%s %s %q: got %q", c.site, c.kind, c.body, got)
		}
	}
}

// A field binding is swapped only in
// a short window after the app sent it (the person's submit), in at most
// three requests, then wiped. A request the person did not start later is
// not swapped.
func TestBrowserFieldSwapWindowAndCount(t *testing.T) {
	now := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	old := browserNow
	browserNow = func() time.Time { return now }
	t.Cleanup(func() { browserNow = old })
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "f1", "qwerTYUI", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	for i := range fieldSwapsLong {
		if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=abcdEFGH" {
			t.Fatalf("swap %d: %q", i, got)
		}
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=qwerTYUI" {
		t.Fatalf("swapped past the count: %q", got)
	}
	// Negative: the spent binding is mask-only; a later
	// answer of the site that echoes the real value comes back masked.
	if got := maskAnswer(s, "www.example.com", `{"bio":"abcdEFGH"}`); got != `{"bio":"qwerTYUI"}` {
		t.Fatalf("a spent binding's echo: %q", got)
	}
	if err := s.browser.setSecret(fieldFrame("example.com", "f2", "zxcvBNMA", "ponmLKJI")); err != nil {
		t.Fatal(err)
	}
	now = now.Add(fieldSwapWindow + time.Second)
	if got := swapForm(s, "example.com", "p=zxcvBNMA"); got != "p=zxcvBNMA" {
		t.Fatalf("swapped after the window: %q", got)
	}
}

// A short value is swapped in one request
// only, and never used to mask an answer, so an answer that echoes all
// candidates does not show where the real one is.
func TestBrowserFieldShortNotMaskedOneSwap(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "cvc", "481", "123")); err != nil {
		t.Fatal(err)
	}
	s.browser.mu.RLock()
	reals := s.browser.realsOf("pay.example.com")
	s.browser.mu.RUnlock()
	for _, r := range reals {
		if r.real == "123" || r.held == "481" {
			t.Fatalf("a short value is listed for masking: %+v", r)
		}
	}
	if got := swapForm(s, "example.com", "c=481"); got != "c=123" {
		t.Fatalf("first swap: %q", got)
	}
	if got := swapForm(s, "example.com", "c=481"); got != "c=481" {
		t.Fatalf("second swap of a short value: %q", got)
	}
}

// Two fields whose short fakes are equal
// with different real values: neither is swapped (no first-entry guess).
func TestBrowserFieldEqualShortFakes(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "a", "481", "123")); err != nil {
		t.Fatal(err)
	}
	if err := s.browser.setSecret(fieldFrame("example.com", "b", "481", "999")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "x=481"); got != "x=481" {
		t.Fatalf("an ambiguous fake was swapped: %q", got)
	}
}

// A JSON serializer that escapes "/"
// or "<>&" makes the swap miss; the fake goes out, which fails closed.
func TestBrowserFieldEscapedJSONNotSwapped(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "f1", "ab/c<d&e", "xy#z$w%v")); err != nil {
		t.Fatal(err)
	}
	var carried []realPair
	for _, body := range []string{`{"p":"ab\/c<d&e"}`, `{"p":"ab/c\u003cd\u0026e"}`} {
		if got := string(s.browserSwapBody([]byte(body), "example.com", "application/json", &carried)); got != body {
			t.Fatalf("escaped JSON swapped: %q", got)
		}
	}
}

// A drop sends no value, and a drop for one run's scope
// never removes the same field id of another run.
func TestBrowserFieldDropOtherScope(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "f1", "qwerTYUI", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	other := "run-2"
	if err := s.browser.setSecret(wire.SetBrowserSecret{Scope: other, Site: "example.com", Field: "f1", Drop: true}); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "p=qwerTYUI"); got != "p=abcdEFGH" {
		t.Fatalf("another run's drop removed the field: %q", got)
	}
	bad := wire.SetBrowserSecret{Scope: brScope, Site: "example.com", Field: "f1", Drop: true, Fake: "x", Secret: wire.NewSecret([]byte("y"))}
	if err := s.browser.setSecret(bad); err == nil {
		t.Fatal("a drop with a value was taken")
	}
}

// maskAnswer masks body as an answer of host is masked.
func maskAnswer(s *Server, host, body string) string {
	s.browser.mu.RLock()
	reals := s.browser.realsOf(host)
	s.browser.mu.RUnlock()
	m := &mask{}
	m.addBrowser(reals)
	out, _ := io.ReadAll(newMaskReader(strings.NewReader(body), m))
	return string(out)
}

// A short value, once spent, is not masked in answers, whole
// or inside other text (it would be a guessing oracle).
func TestBrowserFieldShortSpentNotMasked(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "cvc", "481", "123")); err != nil {
		t.Fatal(err)
	}
	if got := swapForm(s, "example.com", "c=481"); got != "c=123" {
		t.Fatalf("swap: %q", got)
	}
	for _, body := range []string{`{"cvc":"123"}`, `a=1&cvc=123`, `order 91234 at 12:30`} {
		if got := maskAnswer(s, "example.com", body); got != body {
			t.Errorf("%q: got %q", body, got)
		}
	}
}

// Negative: a card number is masked whole, but a start of
// it at the end of an answer is not starred, so an echo cannot be guessed
// digit by digit.
func TestBrowserFieldCardNoPrefixOracle(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "cc", "9876543210987654", "4111111111111111")); err != nil {
		t.Fatal(err)
	}
	if got := maskAnswer(s, "example.com", "n=4111111111111111"); got != "n=9876543210987654" {
		t.Fatalf("whole: %q", got)
	}
	if got := maskAnswer(s, "example.com", "q=4111111111"); got != "q=4111111111" {
		t.Fatalf("a start was masked: %q", got)
	}
}

// Negative: a short value is never listed for masking, so an
// answer that echoes every candidate comes back unchanged and shows no
// position of the real one. A long value is still masked.
func TestBrowserFieldShortNoOracle(t *testing.T) {
	s := &Server{}
	if err := s.browser.setSecret(fieldFrame("example.com", "cvc", "481", "123")); err != nil {
		t.Fatal(err)
	}
	if err := s.browser.setSecret(fieldFrame("example.com", "pw", "qwerTYUI", "abcdEFGH")); err != nil {
		t.Fatal(err)
	}
	s.browser.mu.RLock()
	for _, r := range s.browser.realsOf("example.com") {
		if r.real == "123" || r.held == "481" {
			t.Fatalf("a short value is listed for masking: %+v", r)
		}
	}
	s.browser.mu.RUnlock()
	var cands []string
	for i := 0; i < 1000; i++ {
		cands = append(cands, fmt.Sprintf("%03d", i))
	}
	bodies := []string{
		`["` + strings.Join(cands, `","`) + `"]`,
		"c=" + strings.Join(cands, "&c="),
	}
	for _, body := range bodies {
		if got := maskAnswer(s, "example.com", body); got != body {
			t.Fatalf("an echoed candidate list changed: a signal for the real value")
		}
	}
	if got := swapForm(s, "example.com", "c=481"); got != "c=123" {
		t.Fatalf("swap: %q", got)
	}
	// After its swap the short value is still not masked.
	if got := maskAnswer(s, "example.com", `{"cvc":"123"}`); got != `{"cvc":"123"}` {
		t.Fatalf("a spent short value was masked: %q", got)
	}
	if got := maskAnswer(s, "example.com", `{"p":"abcdEFGH"}`); got != `{"p":"qwerTYUI"}` {
		t.Fatalf("a long value lost its mask: %q", got)
	}
}
