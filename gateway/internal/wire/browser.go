package wire

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// Agent browser frames. The real values of a
// person's sign-ins live on the Mac: aviaryd hands them to av-injector, which
// keeps them in memory only and swaps them for the placeholders and fakes the
// VM holds.
const (
	// TypeSetBrowserSecret binds a password fake to its real value and its
	// site, from aviaryd to av-injector.
	TypeSetBrowserSecret Type = "set-browser-secret"
	// TypeBrowserCookies hands the cookies of a scope to av-injector. It
	// also switches the cookie swap on and names the run's scope.
	TypeBrowserCookies Type = "browser-cookies"
	// TypeBrowserCookieSeen tells aviaryd that a site set a cookie, which
	// the VM got as a placeholder. It carries the real value, so aviaryd can
	// keep it in the scope's store.
	TypeBrowserCookieSeen Type = "browser-cookie-seen"
	// TypeClearBrowserScope drops the cookies and password fakes of a scope,
	// or of some sites of it, from av-injector: the person
	// removed those sign-ins in Settings.
	TypeClearBrowserScope Type = "clear-browser-scope"
)

// Agent browser limits.
const (
	// BrowserPlaceholderPrefix starts every cookie placeholder.
	BrowserPlaceholderPrefix = "avs_"
	// BrowserPlaceholderBytes is the length of a cookie placeholder: the
	// prefix and 32 letters and digits.
	BrowserPlaceholderBytes = len(BrowserPlaceholderPrefix) + 32
	// MinBrowserSecretRunes is the shortest password the swap takes.
	// A shorter fake would match too much of a body by
	// chance, so such a password is typed without a fake.
	MinBrowserSecretRunes = 8
	// MaxBrowserCookies is the most items of one browser-cookies frame.
	MaxBrowserCookies = 512
	// MaxCookieNameBytes is the longest cookie name.
	MaxCookieNameBytes = 256
	// MaxCookieValueBytes is the longest cookie value (twice what browsers
	// keep, so no cookie a browser takes is refused).
	MaxCookieValueBytes = 8192
	// MinCookieValueBytes is the shortest cookie value the swap hides.
	// A shorter value cannot be masked out of an answer
	// without masking common text, so it reaches the VM as it is and is
	// never held.
	MinCookieValueBytes = 8
	// MaxCookieAttrsBytes is the longest attribute text of a cookie.
	MaxCookieAttrsBytes = 2048
	// MaxBrowserScopeBytes is the longest scope id.
	MaxBrowserScopeBytes = MaxIdentifierBytes
)

var (
	browserPlaceholderRE = regexp.MustCompile(`^avs_[A-Za-z0-9]{32}$`)
	projectScopeRE       = regexp.MustCompile(`^project-[0-9a-f]{16}$`)
)

// IsBrowserPlaceholder reports whether s has the form of a cookie
// placeholder.
func IsBrowserPlaceholder(s string) bool { return browserPlaceholderRE.MatchString(s) }

// checkScope checks a scope id: run-<run id>,
// project-<16 hex>, or all.
func checkScope(field, s string) error {
	if s == "" {
		return invalid(field, "empty")
	}
	if len(s) > MaxBrowserScopeBytes {
		return invalid(field, "longer than %d bytes", MaxBrowserScopeBytes)
	}
	switch {
	case s == "all", projectScopeRE.MatchString(s):
		return nil
	case strings.HasPrefix(s, "run-") && len(s) > len("run-") && identifierRE.MatchString(s):
		return nil
	}
	return invalid(field, "not a scope id")
}

// checkCookieName checks a cookie name: printable ASCII with no space, ';',
// '=' or ','.
func checkCookieName(field, s string) error {
	if s == "" {
		return invalid(field, "empty")
	}
	if len(s) > MaxCookieNameBytes {
		return invalid(field, "longer than %d bytes", MaxCookieNameBytes)
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c <= 0x20 || c > 0x7e || c == ';' || c == '=' || c == ',' {
			return invalid(field, "not in the allowed form")
		}
	}
	return nil
}

// checkCookieValue checks a real cookie value: not empty, printable ASCII
// with no ';', so it can go back into a Cookie header as it came. The error
// never quotes the value.
func checkCookieValue(field string, s Secret) error {
	b := s.Reveal()
	if len(b) == 0 {
		return invalid(field, "empty")
	}
	if len(b) < MinCookieValueBytes {
		return invalid(field, "shorter than %d bytes", MinCookieValueBytes)
	}
	if len(b) > MaxCookieValueBytes {
		return invalid(field, "longer than %d bytes", MaxCookieValueBytes)
	}
	for _, c := range b {
		if c < 0x20 || c > 0x7e || c == ';' {
			return invalid(field, "a byte outside the cookie value form")
		}
	}
	return nil
}

// fakeClass is the kind of character kept between a password
// and its fake.
func fakeClass(r rune) int {
	switch {
	case r >= 'a' && r <= 'z':
		return 1
	case r >= 'A' && r <= 'Z':
		return 2
	case r >= '0' && r <= '9':
		return 3
	}
	return 4
}

// fakeOther holds the characters a fake uses for every other character: every printable ASCII special character except '"'
// and '\\'. Nothing else settles those two: they are left out so a fake is the
// same text inside a JSON string, where the swap matches it whole.
const fakeOther = "!#$%&'()*+,-./:;<=>?@[]^_`{|}~"

// MaxBrowserFieldBytes is the longest field id of a set-browser-secret frame.
const MaxBrowserFieldBytes = 64

// CheckFakeShape reports whether fake has the shape required between a password
// fake of secret: as many characters; lower case for lower case, upper case
// for upper case, a digit for a digit, one of fakeOther for every other
// character. A fake equal to its secret is refused.
func CheckFakeShape(fake, secret string) bool {
	if fake == secret || !utf8.ValidString(secret) {
		return false
	}
	fr := []rune(fake)
	sr := []rune(secret)
	if len(fr) != len(sr) {
		return false
	}
	for i, r := range sr {
		f := fr[i]
		want := fakeClass(r)
		if want == 4 {
			if !strings.ContainsRune(fakeOther, f) {
				return false
			}
			continue
		}
		if fakeClass(f) != want {
			return false
		}
	}
	return true
}

// SetBrowserSecret binds the fake of one typed password to its real value,
// for requests to Site. Scope is the scope the fake
// belongs to. The real value never appears in a printed form.
type SetBrowserSecret struct {
	Scope  string
	Site   string
	Fake   string
	Secret Secret
	// User is the user name the person typed with the password; empty for
	// a password typed into a page.
	User string
	// Basic marks a fake made for an HTTP sign-in. Only such a fake is
	// swapped inside Authorization: Basic, and only with User; it is never
	// swapped in a body.
	Basic bool
	// Field names the page field a password is typed into, one keystroke
	// at a time. A frame with a field replaces the fake
	// the field had before, so an older, shorter fake is no longer swapped.
	// Empty for a whole password (the HTTP sign-in sheet).
	Field string
	// Drop removes the fake of Field and sends no value: the field became
	// shorter than MinBrowserSecretRunes.
	Drop bool
}

type setBrowserSecretWire struct {
	Scope  string `json:"scope"`
	Site   string `json:"site"`
	Fake   string `json:"fake"`
	Secret string `json:"secret"`
	User   string `json:"user,omitempty"`
	Basic  bool   `json:"basic,omitempty"`
	Field  string `json:"field,omitempty"`
	Drop   bool   `json:"drop,omitempty"`
}

// checkField checks a field id: 1 to MaxBrowserFieldBytes bytes of a-z,
// 0-9 and '-'.
func checkField(f string) error {
	if f == "" || len(f) > MaxBrowserFieldBytes {
		return invalid("field", "empty or longer than %d bytes", MaxBrowserFieldBytes)
	}
	for _, c := range []byte(f) {
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' {
			return invalid("field", "a character outside a-z, 0-9 and -")
		}
	}
	return nil
}

// Type returns TypeSetBrowserSecret.
func (SetBrowserSecret) Type() Type { return TypeSetBrowserSecret }

// Validate checks the frame. The secret is printable text of at least
// MinBrowserSecretRunes characters; the fake has the shape.
func (m SetBrowserSecret) Validate() error {
	if err := checkScope("scope", m.Scope); err != nil {
		return err
	}
	if err := checkHost("site", m.Site, true); err != nil {
		return err
	}
	if m.Field != "" || m.Drop {
		if err := checkField(m.Field); err != nil {
			return err
		}
		if m.Basic || m.User != "" {
			return invalid("field", "set on a fake for HTTP sign-in")
		}
	}
	sec := string(m.Secret.Reveal())
	if m.Drop {
		if sec != "" || m.Fake != "" {
			return invalid("drop", "a fake or secret with drop")
		}
		return nil
	}
	if sec == "" {
		return invalid("secret", "empty")
	}
	if len(sec) > MaxCredentialBytes {
		return invalid("secret", "longer than %d bytes", MaxCredentialBytes)
	}
	if !utf8.ValidString(sec) || !printable(sec) {
		return invalid("secret", "control character or invalid text")
	}
	// A field binding takes any
	// length from one character; the injector swaps a short one only as a
	// whole field or JSON value.
	if utf8.RuneCountInString(sec) < MinBrowserSecretRunes && m.Field == "" {
		return invalid("secret", "shorter than %d characters", MinBrowserSecretRunes)
	}
	if !CheckFakeShape(m.Fake, sec) {
		return invalid("fake", "not the shape of the secret")
	}
	// A Basic user name holds no colon (RFC 7617); the error names no value.
	if len(m.User) > MaxCredentialBytes || !utf8.ValidString(m.User) || !printable(m.User) || strings.Contains(m.User, ":") {
		return invalid("user", "too long, a colon, or a control character")
	}
	if !m.Basic && m.User != "" {
		return invalid("user", "set on a fake that is not for HTTP sign-in")
	}
	return nil
}

// Wipe overwrites the secret of the frame.
func (m SetBrowserSecret) Wipe() { m.Secret.Wipe() }

func (m SetBrowserSecret) wireBody() any {
	return setBrowserSecretWire{Scope: m.Scope, Site: m.Site, Fake: m.Fake, Secret: string(m.Secret.Reveal()), User: m.User, Basic: m.Basic, Field: m.Field, Drop: m.Drop}
}

func decodeSetBrowserSecret(body []byte) (Message, error) {
	var w setBrowserSecretWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := SetBrowserSecret{Scope: w.Scope, Site: w.Site, Fake: w.Fake, Secret: Secret{b: []byte(w.Secret)}, User: w.User, Basic: w.Basic, Field: w.Field, Drop: w.Drop}
	if err := m.Validate(); err != nil {
		m.Wipe()
		return nil, err
	}
	return m, nil
}

// BrowserCookie is one cookie of a scope: the site it is bound to, the host
// that set it, its name, the placeholder the VM holds and the real value.
type BrowserCookie struct {
	Site string
	// Host is the host that set the cookie. A cookie with no Domain in
	// Attrs goes to this host only.
	Host        string
	Name        string
	Placeholder string
	// Value is the real value. An empty Value in a browser-cookies frame
	// removes the placeholder from av-injector.
	Value Secret
	// Attrs is the attribute text of the Set-Cookie line (Domain, Path,
	// expiry, flags), for aviaryd's store. The swap does not read it.
	Attrs string
}

type browserCookieWire struct {
	Site        string `json:"site"`
	Host        string `json:"host"`
	Name        string `json:"name"`
	Placeholder string `json:"placeholder"`
	Value       string `json:"value"`
	Attrs       string `json:"attrs"`
}

func (c BrowserCookie) check(removal bool) error {
	if err := checkHost("site", c.Site, true); err != nil {
		return err
	}
	if err := checkHost("host", c.Host, true); err != nil {
		return err
	}
	if err := checkCookieName("name", c.Name); err != nil {
		return err
	}
	if !IsBrowserPlaceholder(c.Placeholder) {
		return invalid("placeholder", "not in the allowed form")
	}
	if err := checkText("attrs", c.Attrs, MaxCookieAttrsBytes, false); err != nil {
		return err
	}
	if removal && c.Value.Len() == 0 {
		return nil
	}
	if err := checkCookieValue("value", c.Value); err != nil {
		return err
	}
	if string(c.Value.Reveal()) == c.Placeholder {
		return invalid("value", "equals the placeholder")
	}
	return nil
}

func (c BrowserCookie) toWire() browserCookieWire {
	return browserCookieWire{Site: c.Site, Host: c.Host, Name: c.Name, Placeholder: c.Placeholder, Value: string(c.Value.Reveal()), Attrs: c.Attrs}
}

func (w browserCookieWire) fromWire() BrowserCookie {
	return BrowserCookie{Site: w.Site, Host: w.Host, Name: w.Name, Placeholder: w.Placeholder, Value: Secret{b: []byte(w.Value)}, Attrs: w.Attrs}
}

// BrowserCookies hands cookies of a scope to av-injector. The items are
// added to what it holds or replace an item with the same placeholder; an
// item with an empty value removes it. Each item keeps Scope as its own
// scope. A frame with Run set names Scope as the run's scope: it switches
// the cookie swap on, and a cookie a site sets for the first time is
// reported under it. A cookie already held is reported
// under its own scope.
// Nothing else settles removal and on a scope with more items than one frame
// holds: aviaryd sends several frames.
type BrowserCookies struct {
	Scope string
	Run   bool
	Items []BrowserCookie
}

type browserCookiesWire struct {
	Scope string              `json:"scope"`
	Run   bool                `json:"run"`
	Items []browserCookieWire `json:"items"`
}

// Type returns TypeBrowserCookies.
func (BrowserCookies) Type() Type { return TypeBrowserCookies }

// Validate checks the frame.
func (m BrowserCookies) Validate() error {
	if err := checkScope("scope", m.Scope); err != nil {
		return err
	}
	if err := checkList("items", len(m.Items), MaxBrowserCookies); err != nil {
		return err
	}
	seen := make(map[string]bool, len(m.Items))
	for _, c := range m.Items {
		if err := c.check(true); err != nil {
			return err
		}
		if seen[c.Placeholder] {
			return invalid("items", "a placeholder twice")
		}
		seen[c.Placeholder] = true
	}
	return nil
}

// Wipe overwrites every real value of the frame.
func (m BrowserCookies) Wipe() {
	for _, c := range m.Items {
		c.Value.Wipe()
	}
}

func (m BrowserCookies) wireBody() any {
	w := browserCookiesWire{Scope: m.Scope, Run: m.Run, Items: make([]browserCookieWire, len(m.Items))}
	for i, c := range m.Items {
		w.Items[i] = c.toWire()
	}
	return w
}

func decodeBrowserCookies(body []byte) (Message, error) {
	var w browserCookiesWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := BrowserCookies{Scope: w.Scope, Run: w.Run, Items: make([]BrowserCookie, len(w.Items))}
	for i, c := range w.Items {
		m.Items[i] = c.fromWire()
	}
	if err := m.Validate(); err != nil {
		m.Wipe()
		return nil, err
	}
	return m, nil
}

// BrowserCookieSeen reports one cookie a site set, from av-injector to
// aviaryd. The VM got Placeholder in place of Value. aviaryd keeps Value in
// the scope's encrypted store and must never log it or show it
// in the trace.
type BrowserCookieSeen struct {
	Scope string
	BrowserCookie
}

type browserCookieSeenWire struct {
	Scope       string `json:"scope"`
	Site        string `json:"site"`
	Host        string `json:"host"`
	Name        string `json:"name"`
	Placeholder string `json:"placeholder"`
	Value       string `json:"value"`
	Attrs       string `json:"attrs"`
}

// Type returns TypeBrowserCookieSeen.
func (BrowserCookieSeen) Type() Type { return TypeBrowserCookieSeen }

// Validate checks the record. A record with no value is a removal: the site
// deleted or expired the cookie of Placeholder.
func (m BrowserCookieSeen) Validate() error {
	if err := checkScope("scope", m.Scope); err != nil {
		return err
	}
	return m.check(true)
}

// Wipe overwrites the real value of the record.
func (m BrowserCookieSeen) Wipe() { m.Value.Wipe() }

func (m BrowserCookieSeen) wireBody() any {
	return browserCookieSeenWire{Scope: m.Scope, Site: m.Site, Host: m.Host, Name: m.Name, Placeholder: m.Placeholder,
		Value: string(m.Value.Reveal()), Attrs: m.Attrs}
}

func decodeBrowserCookieSeen(body []byte) (Message, error) {
	var w browserCookieSeenWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := BrowserCookieSeen{Scope: w.Scope, BrowserCookie: browserCookieWire{
		Site: w.Site, Host: w.Host, Name: w.Name, Placeholder: w.Placeholder, Value: w.Value, Attrs: w.Attrs,
	}.fromWire()}
	if err := m.Validate(); err != nil {
		m.Wipe()
		return nil, err
	}
	return m, nil
}

// ClearBrowserScope drops every cookie and password fake of Scope that
// av-injector holds, or only those of Sites when Sites is not empty. The swap stays on: a placeholder or fake the VM still holds
// then goes out unchanged, as one of a scope that was never loaded. A site is
// a host; av-injector compares its registrable domain.
type ClearBrowserScope struct {
	Scope string
	Sites []string
}

type clearBrowserScopeWire struct {
	Scope string   `json:"scope"`
	Sites []string `json:"sites"`
}

// Type returns TypeClearBrowserScope.
func (ClearBrowserScope) Type() Type { return TypeClearBrowserScope }

// Validate checks the frame.
func (m ClearBrowserScope) Validate() error {
	if err := checkScope("scope", m.Scope); err != nil {
		return err
	}
	if err := checkList("sites", len(m.Sites), MaxBrowserCookies); err != nil {
		return err
	}
	for _, s := range m.Sites {
		if err := checkHost("sites", s, true); err != nil {
			return err
		}
	}
	return nil
}

func (m ClearBrowserScope) wireBody() any {
	sites := m.Sites
	if sites == nil {
		sites = []string{}
	}
	return clearBrowserScopeWire{Scope: m.Scope, Sites: sites}
}

func decodeClearBrowserScope(body []byte) (Message, error) {
	var w clearBrowserScopeWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := ClearBrowserScope(w)
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}
