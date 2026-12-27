package inject

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"html"
	"io"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
)

// Body errors.
var (
	errPlaceholder  = errors.New("inject: placeholder in a body")
	errBodyTooLarge = errors.New("inject: body over the rule's limit")
)

// placeholderGuard fails a request body as soon as a placeholder shows,
// before the read that completes it is passed on, so the upstream server
// never gets a whole placeholder and never a complete request: the
// connection is closed before the body ends.
type placeholderGuard struct {
	r       io.Reader
	needles [][]byte
	keep    int
	tail    []byte
}

func newPlaceholderGuard(r io.Reader, needles [][]byte) *placeholderGuard {
	keep := 0
	for _, n := range needles {
		keep = max(keep, len(n)-1)
	}
	return &placeholderGuard{r: r, needles: needles, keep: keep}
}

func (g *placeholderGuard) Read(p []byte) (int, error) {
	n, err := g.r.Read(p)
	if n > 0 {
		window := bytes.ToLower(append(append([]byte(nil), g.tail...), p[:n]...))
		for _, nd := range g.needles {
			if bytes.Contains(window, nd) {
				clear(p[:n])
				return 0, errPlaceholder
			}
		}
		if len(window) > g.keep {
			window = window[len(window)-g.keep:]
		}
		g.tail = window
	}
	return n, err
}

// limitReader fails a body of unknown length once it passes the rule's
// limit.
type limitReader struct {
	r    io.Reader
	left int64
}

func (l *limitReader) Read(p []byte) (int, error) {
	n, err := l.r.Read(p)
	l.left -= int64(n)
	if l.left < 0 {
		return 0, errBodyTooLarge
	}
	return n, err
}

// minPartial is the head of a secret: once its first minPartial bytes, in any
// form, show in an answer, masking starts, whether the rest follows or not.
// The head of a secret of at most minPartial bytes is all but its last byte.
// A shorter start passes: it is not enough to rebuild the secret.
const minPartial = 8

// minHold is how much of the token bytes at the end of a read a body holds
// back at least, since they may begin a head. It is fixed, so it does not tell
// how many bytes of a head are escaped: 48 is a head of "\u00XX" escapes.
const minHold = 47

// mask is the set of values an answer must not carry back to av-proxy.
// Each secret of the run is masked in these forms:
//   - as it is;
//   - percent-encoded (query and path rules, upper and lower case hex);
//   - JSON-escaped (with and without HTML escapes, "\/" for "/", upper and
//     lower case hex in "\u00XX");
//   - for the basic slot of the swap, the encoded user:secret pair in
//     standard and URL base64, padded and not, and that value
//     percent-encoded.
//
// The machine can make a server repeat a guess, so what it sees (the bytes,
// their number and when they arrive) must not depend on how much of the guess
// is right beyond the head. So a head stars everything on to the end of its
// token (see extent), without a look at whether the secret goes on there, and
// what waits for the next read is chosen without a look at it too. In a body,
// a frame, a header and the reason phrase every masked byte becomes '*', so the
// declared length stays true and the answer still streams.
//
// The values of the agent browser are "whole" forms: see maskForm.
//
// Not covered: an upstream that changes the secret in another way (another
// encoding, a hash, a change of letter case, a secret spread out over
// non-adjacent bytes, part of the secret other than its start), and a cut-off
// start shorter than the head. Compression is not masked but
// refused: a request that carries a secret asks for no compression, and a
// compressed answer to it is refused (exchange.forward). 1xx answers and
// trailers are not masked because they never reach av-proxy: httpcanon reads
// and drops them.
type mask struct {
	forms []maskForm
	// groups holds the heads of the forms that are not whole, by extent.
	groups []headGroup
	// keep is the longest form less one: what a frameMasker carries over.
	keep int
	// hold and holdAny are how many bytes at the end of a read wait for the
	// next one: hold counts token bytes only, holdAny every byte but a line
	// end. holdAny is set when a head has other bytes than token bytes, or for
	// an exact form. holdLine lets holdAny reach over a line end.
	hold, holdAny int
	holdLine      bool
	// card is the longest exact form less one, 0 without any: see cardTail.
	card int
	// s, basic and gen let a mask in use take the secrets of a set-credential
	// that came after it was built: when s.secretGen differs from
	// gen, the forms are built again. Bytes already sent stay as they were.
	// A mask is used by one goroutine at a time. s is nil in some tests.
	s     *Server
	basic string
	gen   uint64
	// browser holds the real values of the agent browser's sign-ins that
	// the request carried, each with the placeholder
	// or fake the VM holds. They are masked like a slot's secret, and in
	// HTML-escaped form too.
	browser []realPair
}

type maskForm struct {
	secret []byte
	// head is how many bytes of secret are its head.
	head int
	ext  extent
	// whole masks only the whole form, which becomes held, and a possible start
	// of it only where it runs to the end of the scanned bytes. Browser values
	// are whole: many cookies share a long start (JWTs), and a new one must
	// pass unharmed.
	whole bool
	held  []byte
	// exact: see realPair.
	exact bool
}

// headGroup is the heads that share one extent.
type headGroup struct {
	ext   extent
	heads [][]byte
}

// extent says how far the stars go from a head. It is the same for every text
// that follows the head, so it tells nothing about a guess.
//
// A secret of token bytes only has the zero extent: the stars go on to the
// first unit that is no token (see unit), so JSON and event streams stay
// valid. A secret with other bytes, such as a password with a comma, has the
// number of units of its longest form: that many units are starred whatever
// they are, then the token goes on. A fixed count is the safest rule that
// covers the whole form, also when it is cut off or split over frames; it
// tells the length of such a secret to one who has its head, and nothing else.
// A double quote and a line end stop the stars early, unless the secret has
// one itself, so JSON and events stay valid for all other secrets.
type extent struct {
	units       int
	quote, line bool
}

// unit reads one unit at the start of b, which is not empty: a "%XX" or "\uXXXX"
// escape, a backslash with the byte it escapes, or one byte. token reports
// whether it can be in a key: letters, digits, -_.~+/=%, "\/" and "\uXXXX". n is
// 0 when b ends inside an escape. A byte that continues a UTF-8 character
// counts as token, so a character is never starred in part.
func unit(b []byte) (n int, token bool) {
	switch c := b[0]; {
	case c == '%':
		for i := 1; i < 3; i++ {
			if i == len(b) {
				return 0, true
			}
			if !isHex(b[i]) {
				return 1, true
			}
		}
		return 3, true
	case c == '\\':
		switch {
		case len(b) == 1:
			return 0, false
		case b[1] == '/':
			return 2, true
		case b[1] != 'u':
			if b[1] < 0x20 || b[1] >= 0x80 {
				return 1, false
			}
			return 2, false
		}
		for i := 2; i < 6; i++ {
			if i == len(b) {
				return 0, true
			}
			if !isHex(b[i]) {
				return 2, false
			}
		}
		return 6, true
	case c >= 0x80 && c < 0xC0:
		return 1, true
	default:
		return 1, isToken(c)
	}
}

func isHex(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'
}

func isToken(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		strings.IndexByte("-_.~+/=%", c) >= 0
}

// extentOf is the extent of a secret with these forms.
func extentOf(forms []string) extent {
	var e extent
	odd := false
	for _, f := range forms {
		units := 0
		for b := []byte(f); len(b) > 0; units++ {
			n, token := unit(b)
			odd = odd || !token
			e.quote = e.quote || b[0] == '"'
			e.line = e.line || isLineEnd(b[0])
			if n == 0 {
				n = len(b)
			}
			b = b[n:]
		}
		e.units = max(e.units, units)
	}
	if !odd {
		return extent{}
	}
	return e
}

func isLineEnd(c byte) bool { return c == '\n' || c == '\r' }

// encoders give the forms of a secret. For a browser value each is applied to
// the value the VM holds too, so it comes back in the same form.
var encoders = []func(string) string{
	func(v string) string { return v },
	url.QueryEscape,
	url.PathEscape,
	func(v string) string { return lowerPercent(url.QueryEscape(v)) },
	func(v string) string { return lowerPercent(url.PathEscape(v)) },
	func(v string) string { return jsonString(v, true) },
	func(v string) string { return jsonString(v, false) },
	func(v string) string { return strings.ReplaceAll(jsonString(v, false), "/", `\/`) },
	func(v string) string { return upperUnicode(jsonString(v, true)) },
}

// base64Encoders give the forms of the encoded basic pair.
var base64Encoders = []func(string) string{
	b64(base64.StdEncoding),
	b64(base64.RawStdEncoding),
	b64(base64.URLEncoding),
	b64(base64.RawURLEncoding),
	func(v string) string { return url.QueryEscape(b64(base64.StdEncoding)(v)) },
	func(v string) string { return lowerPercent(url.QueryEscape(b64(base64.StdEncoding)(v))) },
}

func b64(e *base64.Encoding) func(string) string {
	return func(v string) string { return e.EncodeToString([]byte(v)) }
}

// maskFor builds the mask of one answer: the current and every past secret
// of each slot. The caller holds s.secretMu for reading, or no
// set-credential can run (tests).
func (s *Server) maskFor(sw *swap) *mask {
	m := &mask{s: s}
	if sw != nil {
		m.basic = sw.basicPlain
	}
	m.build()
	return m
}

// build adds the forms of every secret the slots hold now. It never takes a
// form away: an answer in flight stays masked for the secret its request
// carried, even after the cap of MaxPastSecrets dropped it from the slot.
// The caller holds m.s.secretMu for reading.
func (m *mask) build() {
	m.gen = m.s.secretGen.Load()
	for _, sl := range m.s.slots {
		for _, sec := range append([][]byte{sl.secret}, sl.past...) {
			if len(sec) == 0 {
				continue
			}
			raw := string(sec)
			forms := encodeAll(encoders, raw)
			ext := extentOf(forms)
			for i, enc := range encoders {
				m.add(maskForm{secret: []byte(forms[i]), head: headOf(enc, raw, headBytes(len(raw))), ext: ext})
			}
		}
	}
	if m.basic != "" {
		// The machine chose the user name, so the head is counted from the
		// secret after it: else each length of the name would show other bytes
		// of the secret on their own.
		known := strings.IndexByte(m.basic, ':') + 1
		for _, enc := range base64Encoders {
			m.add(maskForm{secret: []byte(enc(m.basic)), head: base64Head(enc, m.basic, known)})
		}
	}
	m.addBrowserForms()
}

func encodeAll(encs []func(string) string, v string) []string {
	out := make([]string, len(encs))
	for i, enc := range encs {
		out[i] = enc(v)
	}
	return out
}

// headBytes is the head of a secret of n bytes.
func headBytes(n int) int { return max(1, min(minPartial, n-1)) }

// headOf is the head of the form enc(raw): the form of the first k bytes of
// raw, so an escape in the head does not make it easier to guess.
func headOf(enc func(string) string, raw string, k int) int {
	form := enc(raw)
	// A cut inside a UTF-8 character is moved to its end.
	for n := k; n < len(raw) && n < k+4; n++ {
		if h := enc(raw[:n]); h != "" && strings.HasPrefix(form, h) {
			return len(h)
		}
	}
	return min(headBytes(len(form)), len(form))
}

// base64Head is the head of the form enc(plain) of a user:secret pair whose
// secret begins at known: the characters that the head of the secret makes in
// full.
func base64Head(enc func(string) string, plain string, known int) int {
	k := min(known+headBytes(len(plain)-known), len(plain))
	form, n := enc(plain), len(enc(plain[:k/3*3]))
	for i := 0; i < k%3*8/6 && n < len(form); i++ {
		if form[n] == '%' {
			n += 2
		}
		n++
	}
	return max(1, min(n, len(form)-1))
}

// addBrowser adds the real values a request carried to the agent browser's
// site, so the answer is masked for them too.
func (m *mask) addBrowser(pairs []realPair) {
	if len(pairs) == 0 {
		return
	}
	m.browser = append(m.browser, pairs...)
	m.addBrowserForms()
}

func (m *mask) addBrowserForms() {
	encs := append(slices.Clone(encoders), html.EscapeString)
	for _, p := range m.browser {
		forms := encodeAll(encs, p.real)
		ext := extentOf(forms)
		head := p.head
		if head == 0 {
			head = headBytes(len(p.real))
		}
		for i, enc := range encs {
			m.add(maskForm{secret: []byte(forms[i]), head: headOf(enc, p.real, head), ext: ext,
				whole: true, held: []byte(enc(p.held)), exact: p.exact})
		}
	}
}

// refresh builds the forms again when a set-credential came after the last
// build, so an answer in flight is masked for the new secret too. It reports
// whether it did.
func (m *mask) refresh() bool {
	if m.s == nil || m.s.secretGen.Load() == m.gen {
		return false
	}
	m.s.secretMu.RLock()
	defer m.s.secretMu.RUnlock()
	m.build()
	return true
}

// add adds one form, once.
func (m *mask) add(f maskForm) {
	if len(f.secret) == 0 {
		return
	}
	for i := range m.forms {
		if bytes.Equal(m.forms[i].secret, f.secret) {
			m.forms[i].exact = m.forms[i].exact || f.exact && m.forms[i].whole
			m.setHold(m.forms[i])
			return
		}
	}
	m.forms = append(m.forms, f)
	m.keep = max(m.keep, len(f.secret)-1)
	m.setHold(f)
	if f.whole {
		return
	}
	g := slices.IndexFunc(m.groups, func(g headGroup) bool { return g.ext == f.ext })
	if g < 0 {
		g = len(m.groups)
		m.groups = append(m.groups, headGroup{ext: f.ext})
	}
	head := f.secret[:f.head]
	if !slices.ContainsFunc(m.groups[g].heads, func(h []byte) bool { return bytes.Equal(h, head) }) {
		m.groups[g].heads = append(m.groups[g].heads, head)
	}
}

// setHold makes room for the head of f in what a read holds back.
func (m *mask) setHold(f maskForm) {
	m.hold = max(m.hold, minHold, f.head-1)
	for _, c := range f.secret[:f.head] {
		if !holdable(c) {
			m.holdAny = max(m.holdAny, m.hold)
			m.holdLine = m.holdLine || isLineEnd(c)
		}
	}
	if f.exact {
		// No part of an exact form may show, not even that its head was found,
		// so all that could be a start of it waits.
		m.holdAny = max(m.holdAny, len(f.secret)-1)
		m.card = max(m.card, len(f.secret)-1)
	}
}

func holdable(c byte) bool { return isToken(c) || c == '\\' }

// tail returns how many bytes at the end of b wait for the next read, since
// they may begin a head. It looks at the kind of the bytes only and never at
// how well they match, and stops at a line end, so an event passes at once.
func (m *mask) tail(b []byte) int {
	n := 0
	for n < min(m.hold, len(b)) && holdable(b[len(b)-1-n]) {
		n++
	}
	k := 0
	for k < min(m.holdAny, len(b)) && (m.holdLine || !isLineEnd(b[len(b)-1-k])) {
		k++
	}
	return max(n, k)
}

// cardTail returns how many bytes at the end of b wait past the pause, since
// they may be the start of a card number: minPartial digits or more, with the
// separators of its forms between them (a space, '-', '+' and "%20"). It looks
// at the kind of the bytes only, so the wait does not tell which digits are
// right. Fewer digits are sent, as many as may show of a key.
func (m *mask) cardTail(b []byte) int {
	least := max(0, len(b)-m.card)
	i, digits, first := len(b), 0, len(b)
	switch {
	case bytes.HasSuffix(b, []byte("%")):
		i--
	case bytes.HasSuffix(b, []byte("%2")):
		i -= 2
	}
	for i > least {
		switch c := b[i-1]; {
		case bytes.HasSuffix(b[:i], []byte("%20")):
			i -= 3
		case c >= '0' && c <= '9':
			i--
			digits++
			first = i
		case c == ' ' || c == '-' || c == '+':
			i--
		default:
			least = i
		}
	}
	if digits < minPartial {
		return 0
	}
	return len(b) - first
}

func lowerPercent(v string) string {
	b := []byte(v)
	for i := 0; i+2 < len(b); i++ {
		if b[i] == '%' {
			b[i+1] = toLowerASCII(b[i+1])
			b[i+2] = toLowerASCII(b[i+2])
		}
	}
	return string(b)
}

func upperUnicode(v string) string {
	b := []byte(v)
	for i := 0; i+5 < len(b); i++ {
		if b[i] == '\\' && b[i+1] == 'u' {
			for j := i + 2; j < i+6; j++ {
				if b[j] >= 'a' && b[j] <= 'f' {
					b[j] -= 'a' - 'A'
				}
			}
			i += 5
		}
	}
	return string(b)
}

func toLowerASCII(c byte) byte {
	if c >= 'A' && c <= 'Z' {
		return c + ('a' - 'A')
	}
	return c
}

// jsonString is v as the inside of a JSON string.
func jsonString(v string, html bool) string {
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(html)
	if e.Encode(v) != nil {
		return ""
	}
	out := strings.TrimSuffix(b.String(), "\n")
	return out[1 : len(out)-1]
}

// span is a whole browser form in the scanned bytes and what it becomes: its
// own placeholder or fake.
type span struct {
	from, to int
	repl     []byte
	exact    bool
}

// run is the stars of one group of heads, on their way through an answer.
type run struct {
	on bool
	// units is how many units are still starred whatever they are.
	units int
	// cut is the start of a unit that the last bytes ended in. It is starred.
	cut []byte
}

// take goes on through b and returns how many bytes of it are starred. The run
// is off after it when it ended in b or right after it.
func (r *run) take(e extent, b []byte) int {
	p := 0
	if had := len(r.cut); had > 0 && len(b) > 0 {
		w := append(slices.Clone(r.cut), b[:min(len(b), 6-had)]...)
		n, token := unit(w)
		if n == 0 {
			r.cut = w
			return len(w) - had
		}
		r.cut = nil
		p = max(n-had, 0)
		if !token && r.units == 0 {
			r.on = false
			return p
		}
		r.units = max(r.units-1, 0)
	}
	for p < len(b) {
		if c := b[p]; c == '"' && !e.quote || isLineEnd(c) && !e.line {
			r.on = false
			return p
		}
		n, token := unit(b[p:])
		if n == 0 {
			r.cut = slices.Clone(b[p:])
			return len(b)
		}
		if !token && r.units == 0 {
			r.on = false
			return p
		}
		p += n
		r.units = max(r.units-1, 0)
	}
	return p
}

// scanner masks a stream of bytes. raw is what it still has of the stream, and
// vis is raw with the stars. The state of the runs is that at the end of raw.
type scanner struct {
	m    *mask
	raw  []byte
	vis  []byte
	runs []run
	// sent is how much of raw is sent already and only kept to be matched.
	sent int
}

func stars(b []byte) {
	for i := range b {
		b[i] = '*'
	}
}

// add takes the next bytes of the stream and stars from every head on.
func (s *scanner) add(p []byte) {
	old := len(s.raw)
	s.raw, s.vis = append(s.raw, p...), append(s.vis, p...)
	from := old
	if s.m.refresh() {
		from = 0
	}
	for len(s.runs) < len(s.m.groups) {
		s.runs = append(s.runs, run{})
	}
	for i := range s.m.groups {
		s.group(&s.m.groups[i], &s.runs[i], old, from)
	}
}

// group stars the runs of one group through raw[old:]. A head that ends after
// from is new.
func (s *scanner) group(g *headGroup, r *run, old, from int) {
	var hits []int
	for _, h := range g.heads {
		for at := max(0, from-len(h)+1); at < len(s.raw); {
			i := bytes.Index(s.raw[at:], h)
			if i < 0 {
				break
			}
			hits = append(hits, at+i)
			at += i + 1
		}
	}
	slices.Sort(hits)
	at := old
	for _, i := range hits {
		if r.on && i > at {
			stars(s.vis[at : at+r.take(g.ext, s.raw[at:i])])
		}
		units := g.ext.units
		if r.on && units > 0 {
			// The count starts again and still covers the form before: a unit
			// that this head cuts in two counts as up to six.
			units += 6
		}
		*r = run{on: true, units: units}
		at = i
	}
	if r.on {
		stars(s.vis[at : at+r.take(g.ext, s.raw[at:])])
	}
}

// whole finds the whole forms in raw. A head so near the end that its form
// could go on after it is not judged by what follows: at the end of the stream
// it is starred on to the end, else its bytes wait, wait being how many.
func (s *scanner) whole(atEnd bool) (found []span, wait int) {
	for _, f := range s.m.forms {
		if !f.whole {
			continue
		}
		head := f.secret[:f.head]
		for at := 0; at < len(s.raw); {
			i := bytes.Index(s.raw[at:], head)
			if i < 0 {
				break
			}
			i += at
			at = i + 1
			if i+len(f.secret) <= len(s.raw) {
				if bytes.HasPrefix(s.raw[i:], f.secret) {
					found = append(found, span{i, i + len(f.secret), f.held, f.exact})
				}
				continue
			}
			if f.exact {
				// A card number: never a start.
				break
			}
			r := run{on: true, units: f.ext.units}
			n := r.take(f.ext, s.raw[i:])
			if !r.on {
				if f.ext.units == 0 {
					at = i + max(n, 1)
				}
				continue
			}
			if atEnd {
				stars(s.vis[i:])
			} else {
				wait = max(wait, len(s.raw)-i)
			}
			break
		}
	}
	return found, wait
}

// drop forgets the first n bytes.
func (s *scanner) drop(n int) {
	raw, vis := slices.Clone(s.raw[n:]), slices.Clone(s.vis[n:])
	clear(s.raw)
	s.raw, s.vis = raw, vis
	s.sent = max(s.sent-n, 0)
}

// text masks a header value or the reason phrase as a body of its own.
func (m *mask) text(v string) string {
	s := scanner{m: m}
	s.add([]byte(v))
	found, _ := s.whole(true)
	return string(s.emit(len(s.raw), len(s.raw), found))
}

func (m *mask) header(h httpcanon.Header) httpcanon.Header {
	out := make(httpcanon.Header, len(h))
	for i, f := range h {
		out[i] = httpcanon.Field{Name: f.Name, Value: m.text(f.Value)}
	}
	return out
}

// maskPause is the longest a byte waits because it may begin a head. It is
// the same for all bytes. When it is over they are sent, and a copy stays to be
// matched: a head that is completed later is starred from there on, so at most
// a head less one byte passes, as at the end of a frame.
const maskPause = 100 * time.Millisecond

// maskReader streams a body with every form masked, across read and chunk
// boundaries. It holds back only the bytes at the end of a read that may begin
// a head or a whole browser value, so an event stream still passes event by
// event, and the former for maskPause at most. A browser value that may still
// become whole waits without a limit: sent in part it could not be replaced any
// more, and a new cookie with the same start must not be starred. So do digits
// that may be a card number (cardTail).
type maskReader struct {
	r   io.Reader
	s   scanner
	buf []byte
	out []byte
	err error
	// pause is maskPause, but in tests.
	pause time.Duration
	// came holds when the bytes came that are not sent yet, oldest first.
	came []arrival
	// res takes the result of the one read that may be under way in the
	// background, into buf; reading says that there is one.
	res     chan readResult
	reading bool
	// released is set when all that a pause may send is sent, until new bytes
	// come.
	released bool
}

type arrival struct {
	n  int
	at time.Time
}

type readResult struct {
	n   int
	err error
}

func newMaskReader(r io.Reader, m *mask) *maskReader {
	return &maskReader{
		r: r, s: scanner{m: m}, buf: make([]byte, httpcanon.StreamBufferBytes),
		pause: maskPause, res: make(chan readResult, 1),
	}
}

// wait returns once no read is under way. The caller closes the source first,
// so the read ends.
func (mr *maskReader) wait() {
	if mr.reading {
		<-mr.res
		mr.reading = false
	}
}

func (mr *maskReader) Read(p []byte) (int, error) {
	for len(mr.out) == 0 {
		if mr.err != nil {
			if len(mr.s.raw) == 0 {
				return 0, mr.err
			}
			found, _ := mr.s.whole(true)
			mr.out = mr.s.emit(len(mr.s.raw), len(mr.s.raw), found)
			continue
		}
		n, err, over := mr.next()
		if over {
			found, wait := mr.s.whole(false)
			// The digits of a card that is complete wait no more.
			done := 0
			for _, f := range found {
				if f.exact {
					done = max(done, f.to)
				}
			}
			wait = max(wait, mr.s.m.cardTail(mr.s.raw[done:]))
			mr.send(len(mr.s.raw)-wait, 0, found)
			mr.released = true
			continue
		}
		mr.err = err
		if n == 0 {
			continue
		}
		mr.came = append(mr.came, arrival{n, time.Now()})
		mr.released = false
		mr.s.add(mr.buf[:n])
		clear(mr.buf[:n])
		if err != nil {
			continue
		}
		found, wait := mr.s.whole(false)
		cut := len(mr.s.raw) - max(wait, mr.s.m.tail(mr.s.raw))
		mr.send(cut, cut, found)
	}
	n := copy(p, mr.out)
	mr.out = mr.out[n:]
	return n, nil
}

// next reads into buf. over reports that the oldest byte that waits has waited
// for the pause; the read then goes on in the background and the next call
// takes its result. Without such a byte the read needs no goroutine.
func (mr *maskReader) next() (n int, err error, over bool) {
	timed := len(mr.came) > 0 && !mr.released
	if !mr.reading && !timed {
		n, err = mr.r.Read(mr.buf)
		return n, err, false
	}
	if !mr.reading {
		mr.reading = true
		go func() {
			n, err := mr.r.Read(mr.buf)
			mr.res <- readResult{n, err}
		}()
	}
	var due <-chan time.Time
	if timed {
		t := time.NewTimer(time.Until(mr.came[0].at.Add(mr.pause)))
		defer t.Stop()
		due = t.C
	}
	select {
	case r := <-mr.res:
		mr.reading = false
		return r.n, r.err, false
	case <-due:
		return 0, nil, true
	}
}

// send is emit, and takes what it sent off came.
func (mr *maskReader) send(cut, done int, found []span) {
	before := len(mr.s.raw) - mr.s.sent
	mr.out = mr.s.emit(cut, done, found)
	n := before - (len(mr.s.raw) - mr.s.sent)
	for n > 0 {
		k := min(n, mr.came[0].n)
		n -= k
		if mr.came[0].n -= k; mr.came[0].n == 0 {
			mr.came = mr.came[1:]
		}
	}
}

// emit returns the bytes up to cut that were not sent yet, masked, and forgets
// those before done; the rest of the sent ones stays to be matched. A whole
// browser form becomes its placeholder or fake, so the body's length changes
// (the answer is sent chunked); a replacement that would cross cut moves cut
// back to its start, so it is made whole in a later emit.
func (s *scanner) emit(cut, done int, found []span) []byte {
	// Overlapping replacements: the longest match wins,
	// then the earliest; a dropped one is starred, so no byte of a real
	// value passes. Stars are applied before the replacements, so the
	// bytes a kept replacement covers are replaced whole. The rest of a value
	// whose first bytes are sent is starred too.
	slices.SortStableFunc(found, func(a, b span) int {
		if la, lb := a.to-a.from, b.to-b.from; la != lb {
			return lb - la
		}
		return a.from - b.from
	})
	var kept []span
	for _, f := range found {
		if f.from < s.sent || slices.ContainsFunc(kept, func(k span) bool { return f.from < k.to && k.from < f.to }) {
			stars(s.vis[f.from:f.to])
		} else {
			kept = append(kept, f)
		}
	}
	slices.SortFunc(kept, func(a, b span) int { return a.from - b.from })
	for i := len(kept) - 1; i >= 0; i-- {
		if kept[i].from < cut && kept[i].to > cut {
			cut = kept[i].from
		}
	}
	var out []byte
	if cut > s.sent {
		for _, k := range kept {
			if k.to <= cut {
				out = append(append(out, s.vis[s.sent:k.from]...), k.repl...)
				s.sent = k.to
			}
		}
		out = append(out, s.vis[s.sent:cut]...)
		s.sent = cut
	}
	s.drop(min(cut, done))
	return out
}

// hasRunSecret reports whether a cookie value holds a whole form of a run
// secret, so the cookie is dropped and never held as a browser cookie.
func (m *mask) hasRunSecret(v string) bool {
	m.refresh()
	for _, f := range m.forms {
		if !f.whole && strings.Contains(v, string(f.secret)) {
			return true
		}
	}
	return false
}

// frameMasker masks the payloads of the WebSocket frames from upstream as
// one stream. A frame cannot wait for the next one, so each frame is masked
// as if the stream ended with it: up to a head less one byte passes at its end.
// The last keep bytes of the frames already sent are kept, so a head or a whole
// form that began in an earlier frame is found in the frames that follow. The
// stars after a head go on over messages too: a server may cut a key anywhere.
type frameMasker struct {
	m *mask
	s scanner
}

func (fm *frameMasker) frame(p []byte) {
	fm.s.m = fm.m
	before := len(fm.s.raw)
	fm.s.add(p)
	found, _ := fm.s.whole(true)
	for _, f := range found {
		stars(fm.s.vis[f.from:f.to])
	}
	copy(p, fm.s.vis[before:])
	if over := len(fm.s.raw) - fm.m.keep; over > 0 {
		fm.s.drop(over)
	}
}
