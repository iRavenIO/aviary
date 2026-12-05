package inject

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/url"
	"slices"
	"strings"

	"gitlab.com/koushamad/aviary/gateway/internal/httpcanon"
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

// minPartial is the shortest start of a masked form that is masked on its
// own, when the rest of the form does not follow: an answer that quotes a
// secret cut off, or a secret whose start ends a WebSocket frame. A form of
// at most minPartial bytes is masked from its first len-1 bytes. A shorter
// start passes: it is not enough to rebuild the secret.
const minPartial = 8

// mask is the set of values an answer must not carry back to av-proxy (B2-2).
// Each secret of the run is masked in these forms:
//   - as it is;
//   - percent-encoded (query and path rules, upper and lower case hex);
//   - JSON-escaped (with and without HTML escapes, "\/" for "/", upper and
//     lower case hex in "\u00XX");
//   - for the basic slot of the swap, the encoded user:secret pair in
//     standard and URL base64, padded and not, and that value
//     percent-encoded.
//
// In a header and in the reason phrase a whole form becomes the same form of
// the placeholder. In a body every masked byte becomes '*', so the declared
// length stays true and the answer still streams.
//
// Not covered: an upstream that changes the secret in another way (another
// encoding, a hash, a change of letter case, a secret spread out over
// non-adjacent bytes, part of the secret other than its start), and a cut-off
// start of a form shorter than minPartial. Compression is not masked but
// refused: a request that carries a secret asks for no compression, and a
// compressed answer to it is refused (exchange.forward). 1xx answers and
// trailers are not masked because they never reach av-proxy: httpcanon reads
// and drops them.
type mask struct {
	forms []maskForm
	// keep is the longest form less one: the most bytes a body may hold back.
	keep int
	// s, basic and gen let a mask in use take the secrets of a set-credential
	// that came after it was built (task R1): when s.secretGen differs from
	// gen, the forms are built again. Bytes already sent stay as they were.
	// A mask is used by one goroutine at a time. s is nil in some tests.
	s     *Server
	basic [2]string
	gen   uint64
}

type maskForm struct {
	secret []byte
	header string
}

// encoders give the forms of a secret. Each is applied to the secret and to
// the placeholder, so a header gets the placeholder in the same form.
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
			for _, enc := range encoders {
				m.add(enc(string(sec)), enc(sl.placeholder))
			}
		}
	}
	if m.basic[0] != "" {
		for _, enc := range base64Encoders {
			m.add(enc(m.basic[0]), enc(m.basic[1]))
		}
	}
	// Longest first, so a header replaces a whole form before a shorter
	// form that is a part of it (unpadded base64 in padded base64).
	slices.SortStableFunc(m.forms, func(a, b maskForm) int { return len(b.secret) - len(a.secret) })
}

// refresh builds the forms again when a set-credential came after the last
// build, so an answer in flight is masked for the new secret too.
func (m *mask) refresh() {
	if m.s == nil || m.s.secretGen.Load() == m.gen {
		return
	}
	m.s.secretMu.RLock()
	defer m.s.secretMu.RUnlock()
	m.build()
}

// add adds one form, once.
func (m *mask) add(secret, header string) {
	if secret == "" {
		return
	}
	for _, f := range m.forms {
		if string(f.secret) == secret {
			return
		}
	}
	m.forms = append(m.forms, maskForm{secret: []byte(secret), header: header})
	m.keep = max(m.keep, len(secret)-1)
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

func partialLen(n int) int { return max(1, min(minPartial, n-1)) }

// span is a range of bytes to mask.
type span struct{ from, to int }

// spans finds the ranges of b to mask: every whole form, and every start of
// a form of at least partialLen bytes. A start that runs to the end of b is
// a range only when atEnd is set; otherwise it may go on in the next read.
// It reads b only.
func (m *mask) spans(b []byte, atEnd bool) []span {
	var out []span
	for _, f := range m.forms {
		head := f.secret[:partialLen(len(f.secret))]
		for from := 0; from < len(b); {
			i := bytes.Index(b[from:], head)
			if i < 0 {
				break
			}
			i += from
			k := len(head)
			for k < len(f.secret) && i+k < len(b) && b[i+k] == f.secret[k] {
				k++
			}
			if k == len(f.secret) || i+k < len(b) || atEnd {
				out = append(out, span{i, i + k})
			}
			from = i + 1
		}
	}
	return out
}

// star masks the part of each span that falls in b, where b starts at
// offset base of the scanned bytes. It returns how far past the end of b
// the spans reach.
func star(b []byte, base int, sp []span) int {
	over := 0
	for _, s := range sp {
		from, to := max(s.from-base, 0), min(s.to-base, len(b))
		for j := from; j < to; j++ {
			b[j] = '*'
		}
		over = max(over, s.to-base-len(b))
	}
	return over
}

// held returns how many bytes at the end of b may be the start of a form
// and must wait for the next read. It is at most keep.
func (m *mask) held(b []byte) int {
	h := 0
	for _, f := range m.forms {
		for k := min(len(f.secret)-1, len(b)); k > h; k-- {
			if bytes.HasSuffix(b, f.secret[:k]) {
				h = k
				break
			}
		}
	}
	return h
}

// text masks a header value or the reason phrase: whole forms become the
// placeholder in the same form, and a cut-off start of a form becomes '*'.
func (m *mask) text(v string) string {
	m.refresh()
	for _, f := range m.forms {
		v = strings.ReplaceAll(v, string(f.secret), f.header)
	}
	sp := m.spans([]byte(v), true)
	if len(sp) == 0 {
		return v
	}
	b := []byte(v)
	star(b, 0, sp)
	return string(b)
}

func (m *mask) header(h httpcanon.Header) httpcanon.Header {
	out := make(httpcanon.Header, len(h))
	for i, f := range h {
		out[i] = httpcanon.Field{Name: f.Name, Value: m.text(f.Value)}
	}
	return out
}

// maskReader streams a body with every form masked, across read and chunk
// boundaries. It holds back only the bytes at the end of a read that may
// begin a form (at most keep bytes), so an event stream still passes event
// by event, and at the end of the body it masks a held-back tail that is the
// start of a form. The held-back bytes are kept unmasked, so a later form
// that overlaps them is still found; starredTo carries a mask decided in an
// earlier read into the held-back bytes.
type maskReader struct {
	r         io.Reader
	m         *mask
	buf       []byte
	pending   []byte
	starredTo int
	out       []byte
	err       error
}

func newMaskReader(r io.Reader, m *mask) *maskReader {
	return &maskReader{r: r, m: m, buf: make([]byte, httpcanon.StreamBufferBytes)}
}

func (mr *maskReader) Read(p []byte) (int, error) {
	for len(mr.out) == 0 {
		if mr.err != nil {
			if len(mr.pending) > 0 {
				mr.out = mr.emit(len(mr.pending), mr.m.spans(mr.pending, true))
				mr.pending = nil
				continue
			}
			return 0, mr.err
		}
		n, err := mr.r.Read(mr.buf)
		mr.err = err
		if n == 0 {
			continue
		}
		mr.pending = append(mr.pending, mr.buf[:n]...)
		clear(mr.buf[:n])
		mr.m.refresh()
		if err != nil {
			continue
		}
		sp := mr.m.spans(mr.pending, false)
		cut := len(mr.pending) - mr.m.held(mr.pending)
		mr.out = mr.emit(cut, sp)
	}
	n := copy(p, mr.out)
	mr.out = mr.out[n:]
	return n, nil
}

// emit returns the first cut bytes of pending, masked, and keeps the rest
// unmasked in pending.
func (mr *maskReader) emit(cut int, sp []span) []byte {
	out := append([]byte(nil), mr.pending[:cut]...)
	over := star(out, 0, sp)
	for j := 0; j < min(mr.starredTo, cut); j++ {
		out[j] = '*'
	}
	mr.starredTo = max(over, mr.starredTo-cut, 0)
	rest := append([]byte(nil), mr.pending[cut:]...)
	clear(mr.pending)
	mr.pending = rest
	return out
}

// frameMasker masks the payloads of the WebSocket frames from upstream as
// one stream. A frame cannot wait for the next one, so each frame is masked
// as if the stream ended with it (a start of a form of at least partialLen
// bytes at its end is masked), and the last keep bytes of the frames
// already sent are kept unmasked, so a form that began in an earlier frame
// is masked in the frames that follow.
type frameMasker struct {
	m     *mask
	carry []byte
}

func (fm *frameMasker) frame(p []byte) {
	fm.m.refresh()
	if len(p) == 0 || len(fm.m.forms) == 0 {
		return
	}
	w := append(append([]byte(nil), fm.carry...), p...)
	star(p, len(fm.carry), fm.m.spans(w, true))
	if len(w) > fm.m.keep {
		w = w[len(w)-fm.m.keep:]
	}
	clear(fm.carry)
	fm.carry = w
}
