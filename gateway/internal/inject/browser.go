package inject

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The agent browser's swap. A site's cookies
// reach the VM as placeholders and typed passwords as fakes; the real values
// stay here, in memory only, and go back into https requests to the host
// they are bound to. Every real value a request carried is masked out of its
// answer (status, headers, body, WebSocket frames). They are never logged,
// never in an error text and never in a trace record. The only frame that
// carries one is browser-cookie-seen, to aviaryd, which keeps it in the
// scope's encrypted store.
//
// Copies left unwiped: Go strings cannot be cleared, so the
// header values a request or an answer carries, the strings of the mask's
// forms and the encoded value of a body swap stay in memory until the
// garbage collector reuses them. Byte slices the swap owns (the store, the
// read body, the swapped body after it is sent) are cleared.

// MaxBrowserBody is the largest request body the password swap reads. A larger body passes unchanged and is traced.
const MaxBrowserBody = 1 << 20

// MaxBrowserAnswerBytes bounds an answer the browser mask opens from gzip
// or deflate. 64 MiB, so a page or a
// script passes and a compression bomb ends the answer.
const MaxBrowserAnswerBytes = 64 << 20

// errAnswerTooLarge ends an opened answer past MaxBrowserAnswerBytes.
var errAnswerTooLarge = errors.New("inject: opened answer over the limit")

// inflateReader opens a gzip or deflate answer on its first read.
type inflateReader struct {
	src  io.Reader
	gzip bool
	r    io.Reader
	n    int64
	over bool
}

// newInflateReader returns a reader for an answer in one gzip or deflate
// encoding, or nil for any other encoding or a list of them.
// Nothing else settles raw deflate: "deflate" is read as zlib (RFC 9110 8.4.1.2).
func newInflateReader(h httpcanon.Header, src io.Reader) *inflateReader {
	vals := h.Values("content-encoding")
	if len(vals) != 1 {
		return nil
	}
	switch strings.ToLower(strings.TrimSpace(vals[0])) {
	case "gzip", "x-gzip":
		return &inflateReader{src: src, gzip: true}
	case "deflate":
		return &inflateReader{src: src}
	}
	return nil
}

func (ir *inflateReader) Read(p []byte) (int, error) {
	if ir.over {
		return 0, errAnswerTooLarge
	}
	if ir.r == nil {
		var err error
		if ir.gzip {
			ir.r, err = gzip.NewReader(ir.src)
		} else {
			ir.r, err = zlib.NewReader(ir.src)
		}
		if err != nil {
			return 0, err
		}
	}
	n, err := ir.r.Read(p)
	ir.n += int64(n)
	if ir.n > MaxBrowserAnswerBytes {
		ir.over = true
		clear(p[:n])
		return 0, errAnswerTooLarge
	}
	return n, err
}

// MaxBrowserCookiesHeld is the most cookies av-injector holds. A site that sets more new cookies than this gets them dropped, so
// no real value reaches the VM and the memory stays bounded.
const MaxBrowserCookiesHeld = 20000

// Reasons and alert details of the browser swap: fixed texts, never a value.
const (
	ReasonBrowserPlaceholder = "browser cookie placeholder sent to a site other than its own"
	ReasonBrowserBodyLarge   = "browser swap skipped: request body over 1 MiB"
	ReasonBrowserPlainHTTP   = "browser swap skipped: plain http"
	ReasonBrowserBasicUser   = "browser swap skipped: sign-in user is not the one the person typed"
	ReasonBrowserEncoding    = "upstream answer refused: compressed in an encoding the browser mask cannot open"
	ReasonBrowserAnswerLarge = "answer ended: opened answer over the browser mask's limit"
	ReasonBrowserRange       = "upstream answer refused: a partial answer the browser mask would change"
	detailBrowserPlaceholder = "a browser cookie placeholder was sent to a site other than its own"
)

// csrfHeaders are the request fields besides cookie where a cookie
// placeholder is swapped: page script copies a cookie into them.
var csrfHeaders = []string{"cookie", "x-csrf-token", "x-xsrf-token", "x-csrf"}

// browserCookie is one cookie the VM holds as a placeholder.
type browserCookie struct {
	scope string
	site  string
	// host set the cookie; domain is its Domain attribute, empty for a
	// host-only cookie.
	host, domain string
	key          cookieKey
	value        []byte
}

// cookieKey names a cookie the way a browser keeps it apart: site, name,
// where it goes (the host, or the Domain) and Path. A cookie set again under
// the same key keeps its placeholder and its scope.
type cookieKey struct{ site, name, where, path string }

// sendsTo reports whether a browser sends the cookie to host (RFC 6265
// 5.1.3): a host-only cookie to its host, a Domain cookie to the domain and
// its subdomains. The site stays the outer bound.
// Nothing else settles Path: the swap ignores it, as a page of the host may
// read a cookie of another path through the same site anyway.
func (c *browserCookie) sendsTo(host string) bool {
	if siteOf(host) != c.site {
		return false
	}
	if c.domain == "" {
		return host == c.host
	}
	return host == c.domain || strings.HasSuffix(host, "."+c.domain)
}

// browserFake is one password fake and its real value.
type browserFake struct {
	// scope is the scope the fake belongs to, so a clear of the scope
	// drops it.
	scope  string
	fake   string
	secret []byte
	// user and basic: a fake of an HTTP sign-in is swapped only inside
	// Authorization: Basic with this user, never in a body.
	user  string
	basic bool
	// field is the page field the fake was typed into one keystroke at a
	// time; a later frame for the field replaces it.
	field string
	// short marks a fake under MinBrowserSecretRunes: swapped only as
	// a whole form field, multipart part or JSON string, never in a
	// text/plain body, and never used to mask answers: masking a short
	// value by substring shows where it is.
	short bool
	// setAt and swaps: the app sends a field's
	// binding when the person submits or leaves the field; it is swapped
	// only in requests within fieldSwapWindow of that, in at most
	// fieldSwapsLong (fieldSwapsShort for a short value) requests, then
	// wiped.
	setAt time.Time
	swaps int
	// maskOnly: the binding's swaps are spent, it expired,
	// or the field got a new one. Its real value may have left in a
	// request, so it is never swapped again and masked out of the site's
	// answers until the run ends.
	maskOnly bool
}

// The limits of a field binding's swaps. Two minutes, three requests, one for a short value.
const (
	fieldSwapWindow = 2 * time.Minute
	fieldSwapsLong  = 3
	fieldSwapsShort = 1
)

// fieldSwapOK tells whether the field fake f may be swapped now: in its
// window, under its count, and not equal to another field's fake of the
// site with another real value (neither is swapped then).
func fieldSwapOK(f browserFake, list []browserFake, now time.Time) bool {
	if f.field == "" && !f.maskOnly {
		return true
	}
	limit := fieldSwapsLong
	if f.short {
		limit = fieldSwapsShort
	}
	if f.maskOnly || now.Sub(f.setAt) > fieldSwapWindow || now.Before(f.setAt) || f.swaps >= limit {
		return false
	}
	for _, o := range list {
		if !o.maskOnly && o.field != f.field && o.fake == f.fake && !bytes.Equal(o.secret, f.secret) {
			return false
		}
	}
	return true
}

// realPair is a real value and what the VM holds in its place.
type realPair struct {
	real, held string
	// exact: masked only as a whole, never by a start at
	// the end of a body, so an echo cannot be guessed digit by digit.
	exact bool
	// head, when set, is how many bytes of real are its head (see minPartial):
	// more than usual when it begins with a user name, which is no secret.
	head int
}

// cardLike tells whether a real value looks like a card number: 12 to 19
// digits, with spaces or dashes between them.
func cardLike(v []byte) bool {
	digits := 0
	for _, c := range v {
		switch {
		case c >= '0' && c <= '9':
			digits++
		case c == ' ' || c == '-':
		default:
			return false
		}
	}
	return digits >= 12 && digits <= 19
}

// browserStore holds the real values of the run's browser. runScope is set
// by a browser-cookies frame with run set; until then no Set-Cookie is
// touched.
type browserStore struct {
	mu       sync.RWMutex
	runScope string
	cookies  map[string]*browserCookie // by placeholder
	byKey    map[cookieKey]string      // placeholder of a key
	fakes    map[string][]browserFake  // by site
}

func (b *browserStore) init() {
	if b.cookies == nil {
		b.cookies = map[string]*browserCookie{}
		b.byKey = map[cookieKey]string{}
		b.fakes = map[string][]browserFake{}
	}
}

// put stores a cookie under its placeholder, replacing (and wiping) the
// cookie that held the placeholder or the key before. The caller holds b.mu
// for writing.
func (b *browserStore) put(ph string, c *browserCookie) {
	b.drop(ph)
	if prev, ok := b.byKey[c.key]; ok {
		b.drop(prev)
	}
	b.cookies[ph] = c
	b.byKey[c.key] = ph
}

// drop removes and wipes the cookie of a placeholder. The caller holds b.mu
// for writing.
func (b *browserStore) drop(ph string) {
	old := b.cookies[ph]
	if old == nil {
		return
	}
	clear(old.value)
	delete(b.cookies, ph)
	if b.byKey[old.key] == ph {
		delete(b.byKey, old.key)
	}
}

// setSecret takes a set-browser-secret frame. The value is copied; the
// caller wipes the frame. A fake set again for the same site replaces its
// value. The error never holds a value.
func (b *browserStore) setSecret(m wire.SetBrowserSecret) error {
	if err := m.Validate(); err != nil {
		return err
	}
	// aviaryd sends the host the person typed on; the site is
	// computed here only.
	site := siteOf(m.Site)
	if site == "" {
		return errors.New("site is not a registrable domain")
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.init()
	if m.Field != "" {
		// The field's earlier fake (a shorter prefix, or
		// one bound to another site before the page moved) is dropped, so
		// only the fake the field holds now is swapped.
		b.dropField(m.Scope, m.Field)
		if m.Drop {
			return nil
		}
	}
	list := b.fakes[site]
	for i := range list {
		// A field's fake never takes over another entry: short fakes of two
		// fields may be equal.
		if m.Field == "" && list[i].fake == m.Fake {
			clear(list[i].secret)
			list[i].secret = slices.Clone(m.Secret.Reveal())
			list[i].user, list[i].basic, list[i].scope, list[i].field = m.User, m.Basic, m.Scope, m.Field
			return nil
		}
	}
	b.fakes[site] = append(list, browserFake{scope: m.Scope, fake: m.Fake, secret: slices.Clone(m.Secret.Reveal()), user: m.User, basic: m.Basic, field: m.Field,
		short: utf8.RuneCountInString(m.Fake) < wire.MinBrowserSecretRunes, setAt: browserNow()})
	return nil
}

// dropField removes and wipes the fake typed into field of scope, on any
// site. The caller holds b.mu for writing.
func (b *browserStore) dropField(scope, field string) {
	// The real value stays as a mask-only entry for the run
	// (clearScope and wipe remove it), since an earlier swap may have sent
	// it to the site, which can echo it later.
	for _, list := range b.fakes {
		for i := range list {
			if list[i].field == field && list[i].scope == scope && !list[i].maskOnly {
				list[i].maskOnly, list[i].field = true, ""
			}
		}
	}
}

// cookieWhere checks the Domain of a cookie set by host for site and
// returns it, or ok false when a browser would refuse the cookie: a Domain
// that host does not domain-match, or one past the registrable domain.
func cookieWhere(host, site, attrs string) (domain, path string, ok bool) {
	domain, path = cookieScope(attrs)
	if siteOf(host) != site {
		return "", "", false
	}
	if domain == "" {
		return "", path, true
	}
	if host != domain && !strings.HasSuffix(host, "."+domain) {
		return "", "", false
	}
	if siteOf(domain) != site {
		return "", "", false
	}
	return domain, path, true
}

func keyOf(site, name, host, domain, path string) cookieKey {
	where := "host:" + host
	if domain != "" {
		where = "domain:" + domain
	}
	return cookieKey{site: site, name: name, where: where, path: path}
}

// setCookies takes a browser-cookies frame: items are added or replaced; an
// item with no value is removed. The values are copied; the caller wipes the
// frame.
func (b *browserStore) setCookies(m wire.BrowserCookies) error {
	if err := m.Validate(); err != nil {
		return err
	}
	for _, c := range m.Items {
		if siteOf(c.Site) != c.Site {
			return errors.New("site is not a registrable domain")
		}
		if _, _, ok := cookieWhere(c.Host, c.Site, c.Attrs); !ok {
			return errors.New("host or domain outside the cookie's site")
		}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.init()
	if m.Run {
		b.runScope = m.Scope
	}
	for _, c := range m.Items {
		b.drop(c.Placeholder)
		if c.Value.Len() == 0 {
			continue
		}
		if len(b.cookies) >= MaxBrowserCookiesHeld {
			return errors.New("too many browser cookies")
		}
		domain, path, _ := cookieWhere(c.Host, c.Site, c.Attrs)
		b.put(c.Placeholder, &browserCookie{
			scope: m.Scope, site: c.Site, host: c.Host, domain: domain,
			key: keyOf(c.Site, c.Name, c.Host, domain, path), value: slices.Clone(c.Value.Reveal()),
		})
	}
	return nil
}

// clearScope takes a clear-browser-scope frame: it drops
// and wipes every cookie and password fake of the frame's scope, or of its
// sites only. The swap stays on, so a placeholder or fake the VM still holds
// goes out unchanged from now on.
func (b *browserStore) clearScope(m wire.ClearBrowserScope) error {
	if err := m.Validate(); err != nil {
		return err
	}
	sites := make(map[string]bool, len(m.Sites))
	for _, h := range m.Sites {
		sites[siteOf(h)] = true
	}
	hit := func(scope, site string) bool {
		return scope == m.Scope && (len(sites) == 0 || sites[site])
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.init()
	for ph, c := range b.cookies {
		if hit(c.scope, c.site) {
			b.drop(ph)
		}
	}
	for site, list := range b.fakes {
		kept := list[:0]
		for _, f := range list {
			if hit(f.scope, site) {
				clear(f.secret)
				continue
			}
			kept = append(kept, f)
		}
		clear(list[len(kept):])
		if len(kept) == 0 {
			delete(b.fakes, site)
		} else {
			b.fakes[site] = kept
		}
	}
	return nil
}

// wipe overwrites every real value and switches the swap off.
func (b *browserStore) wipe() {
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, c := range b.cookies {
		clear(c.value)
	}
	for _, list := range b.fakes {
		for _, f := range list {
			clear(f.secret)
		}
	}
	b.cookies, b.byKey, b.fakes = nil, nil, nil
	b.runScope = ""
}

// cookieScope reads Domain and Path from the attribute text of a Set-Cookie
// line, in lower case, with a leading dot of Domain dropped.
func cookieScope(attrs string) (domain, path string) {
	for _, a := range strings.Split(attrs, ";") {
		k, v, _ := strings.Cut(strings.TrimSpace(a), "=")
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "domain":
			domain = strings.TrimPrefix(strings.ToLower(strings.TrimSpace(v)), ".")
		case "path":
			path = strings.TrimSpace(v)
		}
	}
	return domain, path
}

// eachPlaceholder calls fn for every run of "avs_" and 32 letters and
// digits in s, with its start.
func eachPlaceholder(s string, fn func(at int, ph string)) {
	from := 0
	for {
		i := strings.Index(s[from:], wire.BrowserPlaceholderPrefix)
		if i < 0 {
			return
		}
		at := from + i
		end := at + wire.BrowserPlaceholderBytes
		if end <= len(s) && wire.IsBrowserPlaceholder(s[at:end]) {
			fn(at, s[at:end])
		}
		from = at + 1
	}
}

// foreign reports whether s holds a known placeholder bound to a site other
// than site, as it is or after percent-decoding. The caller holds b.mu.
//
// Limit: the check knows only the placeholders this
// injector holds, in plain or percent-encoded form. A placeholder in another
// encoding (a JSON \u escape, base64) or from a scope that was not loaded
// goes out unrefused. No real value leaves that way: the swap puts a real
// value only into requests to the cookie's own host.
func (b *browserStore) foreign(s, site string) bool {
	forms := []string{s}
	if u, err := url.QueryUnescape(s); err == nil && u != s {
		forms = append(forms, u)
	}
	if u, err := url.PathUnescape(s); err == nil && u != s {
		forms = append(forms, u)
	}
	bad := false
	for _, f := range forms {
		eachPlaceholder(f, func(_ int, ph string) {
			if c := b.cookies[ph]; c != nil && c.site != site {
				bad = true
			}
		})
	}
	return bad
}

// swapCookies puts the real value of every placeholder whose cookie a
// browser sends to host in s, and adds each to carried. It reports whether
// s held a placeholder of the host's site. The caller holds b.mu and has
// checked s with foreign.
func (b *browserStore) swapCookies(s, host string, carried *[]realPair) (string, bool) {
	if !strings.Contains(s, wire.BrowserPlaceholderPrefix) {
		return s, false
	}
	site := siteOf(host)
	var out strings.Builder
	last, own := 0, false
	eachPlaceholder(s, func(at int, ph string) {
		c := b.cookies[ph]
		if c == nil || c.site != site || at < last {
			return
		}
		own = true
		if !c.sendsTo(host) {
			return
		}
		out.WriteString(s[last:at])
		out.Write(c.value)
		*carried = append(*carried, realPair{real: string(c.value), held: ph})
		last = at + len(ph)
	})
	if last == 0 {
		return s, own
	}
	out.WriteString(s[last:])
	return out.String(), own
}

// isForeign reports whether ph is a known placeholder bound to a site other
// than site.
func (b *browserStore) isForeign(ph, site string) bool {
	b.mu.RLock()
	defer b.mu.RUnlock()
	c := b.cookies[ph]
	return c != nil && c.site != site
}

// errBrowserPlaceholder fails a body that carries a placeholder of another
// site.
var errBrowserPlaceholder = errors.New("inject: browser placeholder of another site in a body")

// browserGuard fails a request body as soon as it shows a known placeholder
// bound to another site, before the read that completes it is
// passed on, as placeholderGuard does for credentials. It looks each
// "avs_" run up in the store, so it costs the same however many cookies the
// store holds. It has the limit of foreign, and sees the raw body only.
type browserGuard struct {
	r    io.Reader
	b    *browserStore
	site string
	tail []byte
}

func (g *browserGuard) Read(p []byte) (int, error) {
	n, err := g.r.Read(p)
	if n > 0 {
		window := append(append([]byte(nil), g.tail...), p[:n]...)
		bad := false
		eachPlaceholder(string(window), func(_ int, ph string) {
			if !bad && g.b.isForeign(ph, g.site) {
				bad = true
			}
		})
		if bad {
			clear(p[:n])
			return 0, errBrowserPlaceholder
		}
		keep := wire.BrowserPlaceholderBytes - 1
		if len(window) > keep {
			window = window[len(window)-keep:]
		}
		g.tail = window
	}
	return n, err
}

// browserPlan is what the head check decided for the body.
type browserPlan struct {
	site string
	// swapBody is set when the body is read and its fakes swapped: an https
	// request to a site with fakes.
	swapBody bool
	// guard is set when the store holds cookies, so the body is checked
	// for placeholders of other sites.
	guard bool
}

// browserHead applies the swap rules to the request head: a known
// placeholder bound to another site in the target or a header refuses the
// request. On https, placeholders of cookies sent to the request's host get
// their real values in the cookie and CSRF fields; the target and other
// fields are never swapped. On plain http nothing is swapped. It returns the plan for the body, or ok false for a refusal.
func (ex *exchange) browserHead(req *httpcanon.Request) (browserPlan, bool) {
	b := &ex.s.browser
	b.mu.RLock()
	defer b.mu.RUnlock()
	if len(b.cookies) == 0 && len(b.fakes) == 0 {
		return browserPlan{}, true
	}
	site := siteOf(req.Host)
	if b.foreign(req.Target, site) {
		return browserPlan{}, false
	}
	for _, f := range req.Header {
		if b.foreign(f.Value, site) {
			return browserPlan{}, false
		}
	}
	plan := browserPlan{site: site, guard: len(b.cookies) > 0}
	https := req.Scheme == "https"
	var discard []realPair
	for i, f := range req.Header {
		if !slices.Contains(csrfHeaders, f.Name) {
			continue
		}
		if !https {
			if _, own := b.swapCookies(f.Value, req.Host, &discard); own {
				ex.note = ReasonBrowserPlainHTTP
			}
			continue
		}
		req.Header[i].Value, _ = b.swapCookies(f.Value, req.Host, &ex.carried)
	}
	// HTTP Basic sign-in: a fake of the site inside
	// Authorization: Basic gets its real value, on https only, with the same
	// rules as a body.
	for i, f := range req.Header {
		if f.Name != "authorization" {
			continue
		}
		if !https {
			if _, own := b.swapBasic(f.Value, site, &discard); own {
				ex.note = ReasonBrowserPlainHTTP
			}
			continue
		}
		if v, own := b.swapBasic(f.Value, site, &ex.carried); own {
			req.Header[i].Value = v
		} else if b.basicOtherUser(f.Value, site) {
			ex.note = ReasonBrowserBasicUser
		}
	}
	plan.swapBody = https && len(b.fakes[site]) > 0
	return plan, true
}

// swapBasic swaps a password fake of site inside an Authorization: Basic
// value (base64 of user:fake becomes base64 of user:real). Only a password
// that is a whole fake is swapped; any other value is returned unchanged
// with own false. On a swap it adds to carried the real value, the decoded
// pair and every base64 form of the pair, so the answer's mask hides them
// all. The caller holds b.mu.
func (b *browserStore) swapBasic(v, site string, carried *[]realPair) (string, bool) {
	scheme, token, ok := strings.Cut(strings.TrimSpace(v), " ")
	if !ok || !strings.EqualFold(scheme, "basic") {
		return v, false
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(strings.TrimSpace(token))
	if err != nil {
		return v, false
	}
	defer clear(raw)
	i := bytes.IndexByte(raw, ':')
	if i < 0 {
		return v, false
	}
	user, pass := raw[:i], raw[i+1:]
	for _, f := range b.fakes[site] {
		if !f.basic || string(pass) != f.fake || string(user) != f.user {
			continue
		}
		realPairBytes := make([]byte, 0, len(user)+1+len(f.secret))
		realPairBytes = append(append(append(realPairBytes, user...), ':'), f.secret...)
		heldPair := string(user) + ":" + f.fake
		realPair1 := string(realPairBytes)
		out := scheme + " " + base64.StdEncoding.EncodeToString(realPairBytes)
		clear(realPairBytes)
		*carried = append(*carried, realPair{real: string(f.secret), held: f.fake}, realPair{real: realPair1, held: heldPair, head: len(user) + 1 + headBytes(len(f.secret))})
		for _, enc := range base64Encoders {
			*carried = append(*carried, realPair{real: enc(realPair1), held: enc(heldPair), head: base64Head(enc, realPair1, len(user)+1)})
		}
		return out, true
	}
	return v, false
}

// basicOtherUser reports whether v is Authorization: Basic with a sign-in
// fake of site under a user other than the one the person typed: the
// request goes out unchanged (the fake is only a random string) and is
// traced. The caller holds b.mu.
func (b *browserStore) basicOtherUser(v, site string) bool {
	scheme, token, ok := strings.Cut(strings.TrimSpace(v), " ")
	if !ok || !strings.EqualFold(scheme, "basic") {
		return false
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(strings.TrimSpace(token))
	if err != nil {
		return false
	}
	defer clear(raw)
	i := bytes.IndexByte(raw, ':')
	if i < 0 {
		return false
	}
	pass := string(raw[i+1:])
	for _, f := range b.fakes[site] {
		if f.fake == pass {
			return true
		}
	}
	return false
}

// bodyKind is the media type a fake is swapped in, or "" for a body
// that passes unchanged.
func bodyKind(h httpcanon.Header) string {
	if enc, _ := h.Get("content-encoding"); enc != "" && !strings.EqualFold(enc, "identity") {
		return ""
	}
	ct, _ := h.Get("content-type")
	mt, _, err := mime.ParseMediaType(ct)
	if err != nil {
		return ""
	}
	switch mt {
	case "application/x-www-form-urlencoded", "application/json", "multipart/form-data", "text/plain":
		return mt
	}
	// Nothing else settles other types: the body passes unchanged, so a fake
	// stays a fake.
	return ""
}

// browserBody applies the plan to the body. It returns false when the
// request was refused.
func (ex *exchange) browserBody(req *httpcanon.Request, p browserPlan) bool {
	if req.ContentLength == 0 || (!p.swapBody && !p.guard) {
		return true
	}
	if p.guard {
		req.Body = &browserGuard{r: req.Body, b: &ex.s.browser, site: p.site}
	}
	if !p.swapBody {
		return true
	}
	if req.ContentLength != httpcanon.UnknownLength && req.ContentLength > MaxBrowserBody {
		ex.browserLarge()
		return true
	}
	buf, err := io.ReadAll(io.LimitReader(req.Body, MaxBrowserBody+1))
	if err != nil {
		clear(buf)
		switch {
		case errors.Is(err, errBrowserPlaceholder):
			ex.refuse(http.StatusForbidden, ReasonBrowserPlaceholder)
			ex.alertDetail(wire.AlertPlaceholderMisuse, detailBrowserPlaceholder)
		case errors.Is(err, errPlaceholder):
			ex.refuse(http.StatusForbidden, ReasonPlaceholder)
			ex.alert(wire.AlertPlaceholderMisuse)
		case errors.Is(err, errBodyTooLarge):
			ex.refuse(http.StatusForbidden, ReasonBodyTooLarge)
		default:
			ex.refuse(http.StatusBadRequest, ReasonRequestFailed)
		}
		return false
	}
	if len(buf) > MaxBrowserBody {
		// Chunked and over the limit: what was read (and guarded) goes
		// first, the rest follows through the guard.
		ex.browserLarge()
		req.Body = io.MultiReader(bytes.NewReader(buf), req.Body)
		return true
	}
	out := buf
	if kind := bodyKind(req.Header); kind != "" {
		out = ex.s.browserSwapBody(buf, p.site, kind, &ex.carried)
	}
	if !sameArray(out, buf) {
		clear(buf)
	}
	ex.sentBody = out
	req.Body = bytes.NewReader(out)
	req.ContentLength = int64(len(out))
	req.BodyDeclared = true
	return true
}

// browserSwapBody swaps every fake of site that is a whole value in b: a form field, a JSON string, a multipart part body, or
// a text/plain line's value. A fake inside a longer value stays. Each real
// value is encoded for the body.
func (s *Server) browserSwapBody(b []byte, site, kind string, carried *[]realPair) []byte {
	br := &s.browser
	br.mu.Lock()
	defer br.mu.Unlock()
	out := b
	now := browserNow()
	list := br.fakes[site]
	for i, f := range list {
		if f.basic || (f.short && kind == "text/plain") || !fieldSwapOK(f, list, now) {
			continue
		}
		next, n := swapWhole(out, kind, []byte(f.fake), f.secret)
		if n > 0 {
			if !sameArray(next, out) && !sameArray(out, b) {
				clear(out)
			}
			out = next
			if !f.short {
				*carried = append(*carried, realPair{real: string(f.secret), held: f.fake, exact: cardLike(f.secret)})
			}
			if f.field != "" {
				list[i].swaps++
				if !fieldSwapOK(list[i], nil, now) {
					// Spent, so mask-only from now on.
					list[i].maskOnly, list[i].field = true, ""
				}
			}
		}
	}
	return out
}

// swapWhole replaces every whole value equal to fake in b with real,
// encoded for kind, and returns the result and the count. With no match it
// returns b.
func swapWhole(b []byte, kind string, fake, real []byte) ([]byte, int) {
	if len(b) == 0 {
		return b, 0
	}
	if kind == "application/x-www-form-urlencoded" {
		// A fake may hold special characters, which the
		// form encodes, so each field's value is compared decoded.
		return swapFormFields(b, fake, []byte(url.QueryEscape(string(real))))
	}
	if !bytes.Contains(b, fake) {
		return b, 0
	}
	switch kind {
	case "text/plain":
		// The text/plain form encoding: name=value lines.
		if bytes.Equal(bytes.TrimRight(b, "\r\n"), fake) {
			return append(append([]byte(nil), real...), b[len(fake):]...), 1
		}
		return swapFields(b, []byte("\r\n"), fake, real)
	case "application/json":
		quoted := append(append([]byte{'"'}, fake...), '"')
		enc := append(append([]byte{'"'}, jsonString(string(real), false)...), '"')
		var out []byte
		n, last := 0, 0
		for from := 0; ; {
			i := bytes.Index(b[from:], quoted)
			if i < 0 {
				break
			}
			at := from + i
			from = at + 1
			if escapedAt(b, at) {
				continue
			}
			out = append(append(out, b[last:at]...), enc...)
			last = at + len(quoted)
			from = last
			n++
		}
		if n == 0 {
			return b, 0
		}
		return append(out, b[last:]...), n
	case "multipart/form-data":
		pre, post := []byte("\r\n\r\n"), []byte("\r\n--")
		whole := append(append(append([]byte(nil), pre...), fake...), post...)
		repl := append(append(append([]byte(nil), pre...), real...), post...)
		n := bytes.Count(b, whole)
		if n == 0 {
			return b, 0
		}
		return bytes.ReplaceAll(b, whole, repl), n
	}
	return b, 0
}

// escapedAt reports whether the quote at i in a JSON text is escaped: an
// odd number of backslashes before it.
func escapedAt(b []byte, i int) bool {
	k := 0
	for j := i - 1; j >= 0 && b[j] == '\\'; j-- {
		k++
	}
	return k%2 == 1
}

// swapFields swaps the value of every name=value field, split by sep, whose
// value is fake.
func swapFields(b, sep, fake, real []byte) ([]byte, int) {
	parts := bytes.Split(b, sep)
	var made [][]byte
	for i, p := range parts {
		name, value, ok := bytes.Cut(p, []byte("="))
		if ok && bytes.Equal(value, fake) {
			parts[i] = append(append(append([]byte(nil), name...), '='), real...)
			made = append(made, parts[i])
		}
	}
	if len(made) == 0 {
		return b, 0
	}
	out := bytes.Join(parts, sep)
	for _, p := range made {
		clear(p)
	}
	return out, len(made)
}

// swapFormFields swaps the value of every name=value field of a form body
// whose decoded value is fake. A value that does not decode stays.
func swapFormFields(b, fake, real []byte) ([]byte, int) {
	parts := bytes.Split(b, []byte("&"))
	var made [][]byte
	for i, p := range parts {
		name, value, ok := bytes.Cut(p, []byte("="))
		if !ok || len(value) < len(fake) || len(value) > 3*len(fake) {
			continue
		}
		dec, err := url.QueryUnescape(string(value))
		if err != nil || dec != string(fake) {
			continue
		}
		parts[i] = append(append(append([]byte(nil), name...), '='), real...)
		made = append(made, parts[i])
	}
	if len(made) == 0 {
		return b, 0
	}
	out := bytes.Join(parts, []byte("&"))
	for _, p := range made {
		clear(p)
	}
	return out, len(made)
}

// sameArray reports whether a and b share their backing array.
func sameArray(a, b []byte) bool {
	return cap(a) > 0 && cap(b) > 0 && &a[:cap(a)][0] == &b[:cap(b)][0]
}

// browserLarge traces a body the swap skipped.
func (ex *exchange) browserLarge() {
	ex.note = ReasonBrowserBodyLarge
	ex.s.log.Info("browser swap skipped", "host", ex.rec.Name, "reason", ReasonBrowserBodyLarge)
}

// browserResponse rewrites the answer's head for the browser: every
// Set-Cookie value becomes a placeholder bound to the request's site, and a
// real value sent to that host in any other field goes back to its
// placeholder or fake. It returns the records to send to aviaryd.
//
// It also returns every real value the host may see, for the answer's mask.
//
// runSecret reports a cookie value that holds a run secret: such a
// Set-Cookie is dropped and never held. Only the
// value is tested, so a line whose attributes hold part of a secret is still
// rewritten, and m.header masks that part afterwards.
func (s *Server) browserResponse(req *httpcanon.Request, h httpcanon.Header, runSecret func(string) bool) (httpcanon.Header, []wire.BrowserCookieSeen, []realPair) {
	b := &s.browser
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.runScope == "" {
		return h, nil, nil
	}
	// The Set-Cookie lines go first, so a value this answer sets is masked
	// in its other fields (a redirect that carries it) too.
	rewritten := make([]string, len(h))
	drop := make([]bool, len(h))
	var seen []wire.BrowserCookieSeen
	for i, f := range h {
		if f.Name != "set-cookie" {
			continue
		}
		if runSecret != nil && runSecret(cookieValue(f.Value)) {
			s.log.Info("browser cookie dropped", "site", siteOf(req.Host), "reason", "holds a run secret")
			drop[i] = true
			continue
		}
		v, rec, keep := b.setCookie(f.Value, req.Host)
		if !keep {
			s.log.Info("browser cookie dropped", "site", siteOf(req.Host))
			drop[i] = true
			continue
		}
		if rec != nil {
			seen = append(seen, *rec)
		}
		rewritten[i] = v
	}
	reals := b.realsOf(req.Host)
	out := make(httpcanon.Header, 0, len(h))
	for i, f := range h {
		switch {
		case drop[i]:
			continue
		case f.Name == "set-cookie":
			f.Value = rewritten[i]
		default:
			f.Value = unswap(f.Value, reals)
		}
		out = append(out, f)
	}
	return out, seen, reals
}

// cookieValue returns the value of a Set-Cookie line.
func cookieValue(line string) string {
	pair, _, _ := strings.Cut(line, ";")
	_, v, _ := strings.Cut(pair, "=")
	return strings.TrimSpace(v)
}

// digestFields describe the bytes of an answer; a rewritten body no longer
// matches them.
var digestFields = []string{"digest", "repr-digest", "content-digest", "content-md5"}

// rewritableHead fixes the head of an answer whose body the browser mask
// may change: the digest fields are removed and a strong ETag is weakened.
func rewritableHead(h httpcanon.Header) httpcanon.Header {
	out := make(httpcanon.Header, 0, len(h))
	for _, f := range h {
		if slices.Contains(digestFields, f.Name) {
			continue
		}
		if f.Name == "etag" && !strings.HasPrefix(f.Value, "W/") {
			f.Value = "W/" + f.Value
		}
		out = append(out, f)
	}
	return out
}

// isOn reports whether the cookie swap is on.
func (b *browserStore) isOn() bool {
	b.mu.RLock()
	defer b.mu.RUnlock()
	return b.runScope != ""
}

// realsOf lists the real values a browser may send to host and their
// placeholders or fakes. The caller holds b.mu.
func (b *browserStore) realsOf(host string) []realPair {
	var out []realPair
	for ph, c := range b.cookies {
		if c.sendsTo(host) {
			out = append(out, realPair{real: string(c.value), held: ph})
		}
	}
	for _, f := range b.fakes[siteOf(host)] {
		// A short value (CVC, expiry, PIN) is
		// never listed here, so it is never masked: any mask of it is a guessing
		// oracle. A card number is masked only as a whole, never by a start.
		if f.short {
			continue
		}
		out = append(out, realPair{real: string(f.secret), held: f.fake, exact: cardLike(f.secret)})
		if f.basic {
			// An answer of the site that echoes a stored
			// Authorization header is masked for the pair and its encodings,
			// with or without a swap in its own request.
			realPair1 := f.user + ":" + string(f.secret)
			heldPair := f.user + ":" + f.fake
			out = append(out, realPair{real: realPair1, held: heldPair, head: len(f.user) + 1 + headBytes(len(f.secret))})
			for _, enc := range base64Encoders {
				out = append(out, realPair{real: enc(realPair1), held: enc(heldPair), head: base64Head(enc, realPair1, len(f.user)+1)})
			}
		}
	}
	return out
}

// unswap replaces every real value in v with what the VM holds for it.
func unswap(v string, reals []realPair) string {
	for _, r := range reals {
		v = strings.ReplaceAll(v, r.real, r.held)
	}
	return v
}

// setCookie rewrites one Set-Cookie value from host. keep false drops the
// line: a cookie with no name, a Domain a browser refuses, or a value the
// store cannot hold would otherwise reach the VM with its real value. A
// value shorter than wire.MinCookieValueBytes passes as it is (see there).
// The caller holds b.mu for writing.
func (b *browserStore) setCookie(line, host string) (string, *wire.BrowserCookieSeen, bool) {
	pair, rest, _ := strings.Cut(line, ";")
	name, value, found := strings.Cut(pair, "=")
	name, value = strings.TrimSpace(name), strings.TrimSpace(value)
	if !found || name == "" {
		return "", nil, false
	}
	site := siteOf(host)
	expired := cookieExpired(strings.TrimSpace(rest), browserNow())
	if value == "" || len(value) < wire.MinCookieValueBytes || expired {
		// A removal, an expired cookie, or a value too short to hide: the
		// cookie held for the same key goes, here and in aviaryd's store.
		rec := b.forget(name, host, site, strings.TrimSpace(rest))
		if expired && value != "" {
			// The VM deletes the cookie; it never gets its real value.
			out := name + "="
			if i := strings.IndexByte(line, ';'); i >= 0 {
				out += line[i:]
			}
			return out, rec, true
		}
		return line, rec, true
	}
	if c := b.cookies[value]; c != nil && c.site == site {
		// A placeholder of this site sent back as it was: nothing real. A value that only has the form is real.
		return line, nil, true
	}
	attrs := strings.TrimSpace(rest)
	domain, path, ok := cookieWhere(host, site, attrs)
	if !ok {
		return "", nil, false
	}
	key := keyOf(site, name, host, domain, path)
	scope := b.runScope
	ph, known := b.byKey[key]
	if known {
		// The cookie keeps the scope it was filed under.
		scope = b.cookies[ph].scope
	} else {
		if len(b.cookies) >= MaxBrowserCookiesHeld {
			return "", nil, false
		}
		ph = newBrowserPlaceholder()
	}
	rec := wire.BrowserCookieSeen{Scope: scope, BrowserCookie: wire.BrowserCookie{
		Site: site, Host: host, Name: name, Placeholder: ph, Value: wire.NewSecret([]byte(value)), Attrs: attrs,
	}}
	if rec.Validate() != nil {
		rec.Wipe()
		return "", nil, false
	}
	b.init()
	b.put(ph, &browserCookie{scope: scope, site: site, host: host, domain: domain, key: key, value: []byte(value)})
	out := name + "=" + ph
	if i := strings.IndexByte(line, ';'); i >= 0 {
		out += line[i:]
	}
	return out, &rec, true
}

// browserNow is the clock of cookie expiry; tests replace it.
var browserNow = time.Now

// cookieExpired reports a Set-Cookie whose attributes delete the cookie:
// Max-Age of zero or less, or else an Expires date that has passed (RFC 6265,
// 5.2.1, 5.2.2 and 5.3: Max-Age wins over Expires).
func cookieExpired(attrs string, now time.Time) bool {
	var expires time.Time
	for _, a := range strings.Split(attrs, ";") {
		k, v, _ := strings.Cut(strings.TrimSpace(a), "=")
		v = strings.TrimSpace(v)
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "max-age":
			if n, err := strconv.ParseInt(v, 10, 64); err == nil {
				return n <= 0
			} else if strings.HasPrefix(v, "-") {
				return true // a negative number too large to parse
			}
		case "expires":
			for _, layout := range []string{http.TimeFormat, time.RFC1123, time.RFC850, time.ANSIC,
				"Mon, 02-Jan-2006 15:04:05 MST", "Mon, 02 Jan 06 15:04:05 MST"} {
				if t, err := time.Parse(layout, v); err == nil {
					expires = t
					break
				}
			}
		}
	}
	return !expires.IsZero() && !expires.After(now)
}

// forget drops the held cookie of a key the site removed and returns the
// removal record for aviaryd (no value), or nil when none was held. The
// caller holds b.mu for writing.
func (b *browserStore) forget(name, host, site, attrs string) *wire.BrowserCookieSeen {
	domain, path, ok := cookieWhere(host, site, attrs)
	if !ok {
		return nil
	}
	ph, known := b.byKey[keyOf(site, name, host, domain, path)]
	if !known {
		return nil
	}
	c := b.cookies[ph]
	rec := wire.BrowserCookieSeen{Scope: c.scope, BrowserCookie: wire.BrowserCookie{
		Site: c.site, Host: c.host, Name: name, Placeholder: ph, Attrs: attrs,
	}}
	b.drop(ph)
	if rec.Validate() != nil {
		return nil
	}
	return &rec
}

const placeholderAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

// newBrowserPlaceholder returns "avs_" and 32 random letters and digits.
func newBrowserPlaceholder() string {
	out := make([]byte, 0, wire.BrowserPlaceholderBytes)
	out = append(out, wire.BrowserPlaceholderPrefix...)
	var buf [64]byte
	for len(out) < wire.BrowserPlaceholderBytes {
		_, _ = rand.Read(buf[:])
		for _, c := range buf {
			// 248 is the largest multiple of 62 under 256: no bias.
			if c < 248 && len(out) < wire.BrowserPlaceholderBytes {
				out = append(out, placeholderAlphabet[c%62])
			}
		}
	}
	return string(out)
}

// recordSeen sends browser-cookie-seen records to aviaryd and wipes them.
// The encoded frame holds the real value, so it is wiped after the write.
func (s *Server) recordSeen(recs []wire.BrowserCookieSeen) {
	for _, m := range recs {
		payload, err := wire.Encode(m)
		m.Wipe()
		if err != nil {
			s.log.Error("browser cookie record refused by its own check", "site", m.Site)
			continue
		}
		err = s.records.WriteFrame(payload)
		clear(payload)
		if err != nil {
			s.fatal(ErrRecordsLost)
			return
		}
	}
}
