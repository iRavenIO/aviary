package inject

import (
	"crypto/sha1" //nolint:gosec // the WebSocket accept value of RFC 6455.
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"math/rand"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The tests here hold one rule: what the machine sees of an answer (bytes,
// their number and when they arrive) must not tell how much of a guess is
// right. A guess shares the head of the key; the rest must make no
// difference.

const (
	knownStart  = "sk-ant-api03-"
	guessableID = knownStart + "QmZ7xKp2Lw9T"
	alphabet    = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
)

// noEscapes is alphabet without the letter that begins a "\uXXXX" escape: a
// guess that has one where another has none is another kind of text.
var noEscapes = strings.ReplaceAll(alphabet, "u", "")

// shape is s with every byte but '*' made equal, so two answers can be
// compared for where they are starred.
func shape(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c != '*' {
			b[i] = '.'
		}
	}
	return string(b)
}

// steal plays the attack: it extends the known start by the
// one candidate whose answer looks different from the others.
func steal(answer func(guesses []string) []string) string {
	known := knownStart
	for len(known) < len(guessableID) {
		guesses := make([]string, len(alphabet))
		for i := range alphabet {
			guesses[i] = known + alphabet[i:i+1]
		}
		seen := map[string][]int{}
		for i, a := range answer(guesses) {
			seen[shape(a)] = append(seen[shape(a)], i)
		}
		next := -1
		for _, at := range seen {
			if len(seen) == 2 && len(at) == 1 {
				next = at[0]
			}
		}
		if next < 0 {
			return known
		}
		known += alphabet[next : next+1]
	}
	return known
}

// TestMaskNoGuessingOracle (negative): the attack learns nothing from a
// body, a body cut in chunks, an event stream, a header or a frame.
func TestMaskNoGuessingOracle(t *testing.T) {
	m := maskOf(guessableID, nil)
	ways := map[string]func(g []string) []string{
		"body": func(g []string) []string {
			return strings.Split(string(readMasked(t, strings.NewReader(strings.Join(g, " ")), m)), " ")
		},
		"end of a body": func(g []string) []string {
			var out []string
			for _, v := range g {
				out = append(out, string(readMasked(t, strings.NewReader(v), m)))
			}
			return out
		},
		"chunks": func(g []string) []string {
			return strings.Split(string(readMasked(t, &chunkReader{s: strings.Join(g, " "), n: 5}, m)), " ")
		},
		"events": func(g []string) []string {
			s := "data: {\"q\":\"" + strings.Join(g, "\"}\n\ndata: {\"q\":\"") + "\"}\n\n"
			return strings.Split(strings.TrimSuffix(string(readMasked(t, strings.NewReader(s), m)), "\n\n"), "\n\n")
		},
		"header": func(g []string) []string { return strings.Split(m.text(strings.Join(g, " ")), " ") },
		"frames": func(g []string) []string {
			var out []string
			for _, v := range g {
				fm := &frameMasker{m: m}
				a, b := []byte(v[:10]), []byte(v[10:]+" .")
				fm.frame(a)
				fm.frame(b)
				out = append(out, string(a)+string(b))
			}
			return out
		},
	}
	for name, way := range ways {
		if got := steal(way); got != knownStart {
			t.Errorf("%s: the attack read the key up to %q", name, got)
		}
	}
}

// TestMaskNoGuessingOracleThroughServer (negative): the same attack with
// real requests, at the key's own host and at a host that never gets it.
func TestMaskNoGuessingOracleThroughServer(t *testing.T) {
	c := newCerts(t)
	up := &upstream{cert: &c.good, answer: func(r *http.Request, _ []byte) string {
		q := r.Header.Get("X-Q")
		if r.URL.Path == "/v1/head" {
			return "HTTP/1.1 200 OK\r\nx-echo: " + q + "\r\ncontent-length: 0\r\n\r\n"
		}
		return "HTTP/1.1 200 OK\r\ncontent-length: " + strconv.Itoa(len(q)) + "\r\n\r\n" + q
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	cfg := testConfig()
	cfg.Credentials[0].Secret = wire.NewSecret([]byte(guessableID))
	e.send(cfg)
	e.send(testStart(wire.ModeAllowlist))
	for deadline := time.Now().Add(5 * time.Second); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("injector did not start")
		}
	}
	for _, own := range []bool{true, false} {
		for _, path := range []string{"/v1/models", "/v1/head"} {
			got := steal(func(g []string) []string {
				h, auth := header("https", plainHost, 443, ruleOpen, ""), ""
				host := plainHost
				if own {
					h, host = header("https", apiHost, 443, ruleAPI, apiSlot), apiHost
					auth = "authorization: " + apiPrefix + apiPlaceholder + "\r\n"
				}
				out := e.do(h, "GET "+path+" HTTP/1.1\r\nhost: "+host+"\r\n"+auth+"x-q: "+strings.Join(g, ",")+"\r\n\r\n")
				if status(t, out) != 200 {
					t.Fatalf("answer: %q", out)
				}
				head, body, _ := strings.Cut(out, "\r\n\r\n")
				if path == "/v1/head" {
					_, body, _ = strings.Cut(head, "x-echo: ")
					body, _, _ = strings.Cut(body, "\r\n")
				}
				return strings.Split(body, ",")
			})
			if got != knownStart {
				t.Errorf("own host %v, %s: the attack read the key up to %q", own, path, got)
			}
		}
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}

// piece is one delivered piece of a body and how much of the source had been
// read when it came.
type piece struct {
	after int
	shape string
}

type countingReader struct {
	r io.Reader
	n int
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

// pieces is all the machine can see of a body that arrives in the given cuts.
func pieces(t *testing.T, m *mask, body string, cuts []int) []piece {
	t.Helper()
	var parts [][]byte
	last := 0
	for _, c := range append(slices.Clone(cuts), len(body)) {
		parts = append(parts, []byte(body[last:c]))
		last = c
	}
	src := &countingReader{r: &splitReader{parts: parts}}
	mr := newMaskReader(src, m)
	mr.pause = time.Hour
	var out []piece
	buf := make([]byte, 1<<16)
	for {
		n, err := mr.Read(buf)
		if n > 0 {
			out = append(out, piece{src.n, shape(string(buf[:n]))})
		}
		if err == io.EOF {
			return out
		}
		if err != nil {
			t.Fatal(err)
		}
	}
}

// other is a byte of the same kind as c but not c, so that a wrong guess has
// the same structure as a right one.
func other(rnd *rand.Rand, c byte) byte {
	kind := noEscapes
	switch {
	case strings.IndexByte(alphabet, c) >= 0:
	case strings.IndexByte("-_.~+=", c) >= 0:
		kind = "-_.~+="
	case strings.IndexByte("!<>&;,$#@", c) >= 0:
		kind = "!<>&;,$#@"
	default:
		return c
	}
	for {
		if o := kind[rnd.Intn(len(kind))]; o != c {
			return o
		}
	}
}

// guessOf is right in its first k bytes and wrong in every byte after them.
func guessOf(rnd *rand.Rand, secret string, k int) string {
	b := []byte(secret)
	for i := k; i < len(b); i++ {
		b[i] = other(rnd, b[i])
	}
	return string(b)
}

func randomKey(rnd *rand.Rand, set string, n int) string {
	b := make([]byte, n)
	for i := range b {
		b[i] = set[rnd.Intn(len(set))]
	}
	return string(b)
}

// TestMaskSameForEveryGuess (negative) is the property: for random keys and
// guesses with the same head, the answer, its pieces, a header and frames
// look the same however much of the guess is right.
func TestMaskSameForEveryGuess(t *testing.T) {
	rnd := rand.New(rand.NewSource(7)) //nolint:gosec // a test needs repeatable values.
	sets := []string{noEscapes + "-_.~+=", noEscapes + "-_.~+=!<>&;,$#@", noEscapes + "!<\"\\"}
	contexts := [][2]string{{"q=", ""}, {"{\"a\":\"", "\"}\n\n"}, {"x ", " and more text"}, {"", ", y"}}
	for round := 0; round < 300; round++ {
		key := randomKey(rnd, noEscapes, 4) + randomKey(rnd, sets[round%len(sets)], 8+rnd.Intn(40))
		for _, browser := range []bool{false, true} {
			m := maskOf(key, nil)
			if browser {
				m = &mask{}
				m.addBrowser([]realPair{{real: key, held: "avs_" + strings.Repeat("Hv1x", 8)}})
			}
			ctx := contexts[rnd.Intn(len(contexts))]
			// A cut-off guess has the same length whatever is right in it.
			size := minPartial + 1 + rnd.Intn(len(key)-minPartial)
			total := len(ctx[0]) + size + len(ctx[1])
			cuts := []int{rnd.Intn(total + 1), rnd.Intn(total + 1), rnd.Intn(total + 1)}
			slices.Sort(cuts)
			var want string
			for k := minPartial; k <= size; k++ {
				body := ctx[0] + guessOf(rnd, key, k)[:size] + ctx[1]
				if browser && strings.Contains(body, key) {
					break // only the complete value gives itself away
				}
				got := fmt.Sprint(pieces(t, m, body, cuts))
				got += "|" + shape(m.text(strings.ReplaceAll(body, "\n", "")))
				fm := &frameMasker{m: m}
				last := 0
				for _, c := range append(slices.Clone(cuts), total) {
					f := []byte(body[last:c])
					fm.frame(f)
					got += "|" + shape(string(f))
					last = c
				}
				if want == "" {
					want = got
				}
				if got != want {
					t.Fatalf("key %q browser %v, %d bytes right in %q cut at %v:\n%s\nwant\n%s", key, browser, k, body, cuts, got, want)
				}
			}
		}
	}
}

// TestMaskHoldTellsNothing (negative): the size of what is held back does not
// tell how much of the head, or of a card number, is right.
func TestMaskHoldTellsNothing(t *testing.T) {
	const card = "4111 1111 1111 1111"
	cards := &mask{}
	cards.addBrowser([]realPair{{real: card, held: "9876 5432 1098 7654", exact: true}})
	rnd := rand.New(rand.NewSource(3)) //nolint:gosec // a test needs repeatable values.
	for name, c := range map[string]struct {
		m      *mask
		secret string
		upTo   int
	}{
		"head": {maskOf(secretMarker, nil), secretMarker, minPartial - 1},
		"card": {cards, card, len(card) - 1},
	} {
		for size := 1; size <= c.upTo; size++ {
			var want string
			for k := 0; k <= size; k++ {
				b := []byte(c.secret)
				for i := k; i < len(b); i++ {
					if b[i] != ' ' && b[i] != '-' {
						b[i] = other(rnd, b[i])
					}
				}
				body := "v=" + string(b[:size]) + "!"
				got := fmt.Sprint(pieces(t, c.m, body, []int{2 + size}))
				if want == "" {
					want = got
				}
				if got != want {
					t.Fatalf("%s: %d of %d bytes right: %s, want %s", name, k, size, got, want)
				}
			}
		}
	}
}

// TestMaskBasicUserNoOracle (negative): the machine chooses the user name of
// a basic pair, so it can move the bytes of the key inside the base64 text.
// A right first byte of the key must not show.
func TestMaskBasicUserNoOracle(t *testing.T) {
	for n := 0; n <= 6; n++ {
		user := strings.Repeat("a", n) + ":"
		m := maskOf(basicMarker, &swap{basicPlain: user + basicMarker})
		for right := 1; right < minPartial-1; right++ {
			guess := base64.StdEncoding.EncodeToString([]byte(user + basicMarker[:right] + strings.Repeat("~", 12)))
			if out := string(readMasked(t, strings.NewReader(guess+" x"), m)); out != guess+" x" {
				t.Fatalf("user of %d bytes, %d bytes of the key right: %q", n, right, out)
			}
		}
		whole := base64.StdEncoding.EncodeToString([]byte(user + basicMarker))
		if out := string(readMasked(t, strings.NewReader(whole+" x"), m)); out != strings.Repeat("*", len(whole))+" x" {
			t.Fatalf("user of %d bytes: %q", n, out)
		}
	}
}

// TestMaskKeepsJSONValid: a key or a guess of one inside JSON leaves the JSON
// valid, also when it is quoted twice, wherever the body is cut.
func TestMaskKeepsJSONValid(t *testing.T) {
	inner := func(v string) string {
		b, _ := json.Marshal(map[string]string{"error": "bad key " + v + "\nnext <" + v + ">"})
		return string(b)
	}
	for _, key := range []string{guessableID, "ab/cd+ef/gh1234567=", `pass!word<9&zz`} {
		m := maskOf(key, nil)
		for _, v := range []string{key, key[:len(key)-1], key[:9] + "AAAA", key + key} {
			for _, doc := range []string{inner(v), inner(inner(v)), strings.ReplaceAll(inner(v), "/", `\/`)} {
				for k := 0; k <= len(doc); k++ {
					out := readMasked(t, &splitReader{parts: [][]byte{[]byte(doc[:k]), []byte(doc[k:])}}, m)
					if !json.Valid(out) || len(out) != len(doc) || strings.Contains(string(out), key[:9]) {
						t.Fatalf("cut at %d: %s\nfrom %s", k, out, doc)
					}
				}
			}
		}
	}
}

// TestMaskEventsPassAtOnce: an event that ends in a new line is delivered
// before the next one arrives, with or without a key in it.
func TestMaskEventsPassAtOnce(t *testing.T) {
	browser := &mask{}
	browser.addBrowser([]realPair{{real: realCookie, held: "avs_" + strings.Repeat("Ev1x", 8)}})
	for _, m := range []*mask{maskOf(guessableID, nil), maskOf(oddSecret, nil), browser} {
		for _, text := range []string{"hello", guessableID, guessableID[:15], "SECRETMARKERS", realCookie[:9]} {
			event := "data: " + text + "\n\n"
			for i, p := range pieces(t, m, event+event+event, []int{len(event), 2 * len(event)}) {
				if p.after != (i+1)*len(event) || len(p.shape) != len(event) || !strings.HasSuffix(p.shape, "..") {
					t.Fatalf("event %d of %q: %+v", i, text, p)
				}
			}
		}
	}
}

// TestMaskWholeKeysAnywhere: every form of a key, plain or with odd bytes, is
// starred whole in a body and in up to three frames, cut at every byte.
func TestMaskWholeKeysAnywhere(t *testing.T) {
	for _, key := range []string{guessableID, oddSecret, `kЖy"\\n%41 %4/u0041<é>`, "two\nlines \"and\" more", `1234567\abcdef`, `12345678%2Fz`} {
		m := maskOf(key, nil)
		for i, enc := range encoders {
			form := enc(key)
			doc := "[ " + form + " ]"
			for k := 0; k <= len(doc); k++ {
				out := string(readMasked(t, &splitReader{parts: [][]byte{[]byte(doc[:k]), []byte(doc[k:])}}, m))
				if len(out) != len(doc) || !strings.HasPrefix(out, "[ "+strings.Repeat("*", len(form))) {
					t.Fatalf("form %d of %q cut at %d: %q", i, key, k, out)
				}
				for j := k; j <= len(doc); j++ {
					fm := &frameMasker{m: m}
					var got []byte
					for _, f := range []string{doc[:k], doc[k:j], doc[j:]} {
						b := []byte(f)
						fm.frame(b)
						got = append(got, b...)
					}
					// Only bytes of the head that ended an earlier frame pass.
					seen := strings.TrimRight(string(got[2:2+len(form)]), "*")
					if !strings.HasPrefix(form, strings.ReplaceAll(seen, "*", "")) || len(seen) >= len(enc(key[:9])) {
						t.Fatalf("form %d of %q in frames cut at %d and %d: %q", i, key, k, j, got)
					}
				}
			}
			if got := m.text(form); got != strings.Repeat("*", len(form)) {
				t.Fatalf("form %d of %q in a header: %q", i, key, got)
			}
		}
	}
}

// TestWebSocketControlFrameInsideKey (negative): a ping between two parts of
// a message does not hide a key that is split over them.
func TestWebSocketControlFrameInsideKey(t *testing.T) {
	const key = "dGhlIHNhbXBsZSBub25jZQ=="
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		sum := sha1.Sum([]byte(r.Header.Get("Sec-WebSocket-Key") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // RFC 6455.
		sec := strings.TrimPrefix(r.Header.Get("Authorization"), apiPrefix)
		frame := func(op byte, p string) string { return string([]byte{op, byte(len(p))}) + p }
		return "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: " +
			base64.StdEncoding.EncodeToString(sum[:]) + "\r\n\r\n" +
			frame(0x01, "a "+sec[:5]) + frame(0x89, "ping") + frame(0x80, sec[5:]+" b")
	}}
	start := testStart(wire.ModeAllowlist)
	start.Policy.Rules[0].WebSocket = true
	e := oddEnv(t, up, start)
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot),
		"GET /v1/ws HTTP/1.1\r\nhost: "+apiHost+"\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-key: "+key+
			"\r\nsec-websocket-version: 13\r\nauthorization: "+apiPrefix+apiPlaceholder+"\r\n\r\n")
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, "ping") || !strings.Contains(out, strings.Repeat("*", len(oddSecret)-5)) {
		t.Fatalf("frames: %q", out)
	}
}

func BenchmarkMaskReader(b *testing.B) {
	m := maskOf(guessableID, nil)
	line := "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"some words of an answer\"}}\n\n"
	for name, body := range map[string]string{
		"plain": strings.Repeat(line, 12000),
		"keys":  strings.Repeat(line+guessableID+" ", 9000),
	} {
		b.Run(name, func(b *testing.B) {
			b.SetBytes(int64(len(body)))
			for i := 0; i < b.N; i++ {
				_, _ = io.Copy(io.Discard, newMaskReader(strings.NewReader(body), m))
			}
		})
	}
}
