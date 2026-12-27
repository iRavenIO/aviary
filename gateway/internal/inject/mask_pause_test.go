package inject

import (
	"crypto/sha1" //nolint:gosec // the WebSocket accept value of RFC 6455.
	"encoding/base64"
	"fmt"
	"io"
	"math/rand"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// The tests here use the clock of synctest, so they do not depend on the load
// of the machine. A synctest bubble fails when a goroutine is left in it.

// step is a piece of an answer and how long the server waits before it.
type step struct {
	wait time.Duration
	text string
}

type stepReader struct{ steps []step }

func (r *stepReader) Read(p []byte) (int, error) {
	if len(r.steps) == 0 {
		return 0, io.EOF
	}
	st := r.steps[0]
	r.steps = r.steps[1:]
	time.Sleep(st.wait)
	return copy(p, st.text), nil
}

type arrivedPiece struct {
	at   time.Duration
	text string
}

// arrive reads an answer in a bubble of its own and tells what came when.
func arrive(t *testing.T, m *mask, steps ...step) []arrivedPiece {
	t.Helper()
	var out []arrivedPiece
	synctest.Test(t, func(t *testing.T) {
		start := time.Now()
		mr := newMaskReader(&stepReader{steps: steps}, m)
		buf := make([]byte, 1<<16)
		for {
			n, err := mr.Read(buf)
			if n > 0 {
				out = append(out, arrivedPiece{time.Since(start), string(buf[:n])})
			}
			if err == io.EOF {
				return
			}
			if err != nil {
				t.Fatal(err)
			}
		}
	})
	return out
}

func joined(ps []arrivedPiece) string {
	var b strings.Builder
	for _, p := range ps {
		b.WriteString(p.text)
	}
	return b.String()
}

// TestMaskSendsAfterPause: text without a line end does not wait for the next
// piece, whatever the head of the key looks like.
func TestMaskSendsAfterPause(t *testing.T) {
	for _, key := range []string{guessableID, "pa, ss word 123456"} {
		m := maskOf(key, nil)
		for _, text := range []string{"\x00\x00\x00\x00\x05hello", "Hello wor", "Password: ", `{"id":1}`} {
			got := arrive(t, m, step{0, text}, step{time.Hour, "\nmore\n"})
			if joined(got) != text+"\nmore\n" {
				t.Fatalf("key %q: %+v", key, got)
			}
			n := 0
			for _, p := range got {
				if p.at <= 100*time.Millisecond {
					n += len(p.text)
				}
			}
			if n != len(text) {
				t.Errorf("key %q: %d of the %d bytes of %q came after the pause", key, n, len(text), text)
			}
		}
		// A slow server that sends one byte at a time: no byte is later than the pause.
		var steps []step
		for range 60 {
			steps = append(steps, step{60 * time.Millisecond, "a"})
		}
		sent := 0
		for _, p := range arrive(t, m, steps...) {
			sent += len(p.text)
			due := int((p.at - 100*time.Millisecond) / (60 * time.Millisecond))
			if sent < due {
				t.Fatalf("key %q: %d bytes at %v, want %d", key, sent, p.at, due)
			}
		}
	}
}

// TestMaskKeyOverPause (negative): a key whose parts come with pauses between
// them shows at most its head less one byte; a browser value never shows more
// than that of itself and is never put together again.
func TestMaskKeyOverPause(t *testing.T) {
	ph := "avs_" + strings.Repeat("Pz1x", 8)
	for _, key := range []string{guessableID, oddSecret, realCookie} {
		for _, browser := range []bool{false, true} {
			m := maskOf(key, nil)
			if browser {
				m = &mask{}
				m.addBrowser([]realPair{{real: key, held: ph}})
			}
			for k := 1; k < len(key); k++ {
				for j := k; j < len(key); j++ {
					got := joined(arrive(t, m, step{0, "q=" + key[:k]}, step{time.Second, key[k:j] + ""}, step{time.Second, key[j:]}))
					rest, _ := strings.CutPrefix(got, "q=")
					shown := strings.TrimRight(rest, "*")
					switch {
					case browser && rest == ph:
					case len(rest) == len(key) && len(shown) < minPartial && strings.HasPrefix(key, shown):
					default:
						t.Fatalf("browser %v, %q with pauses at %d and %d: %q", browser, key, k, j, got)
					}
				}
			}
		}
	}
}

// TestMaskPauseSameForEveryGuess (negative): with pauses anywhere, what comes
// and when is the same however much of a guess is right.
func TestMaskPauseSameForEveryGuess(t *testing.T) {
	rnd := rand.New(rand.NewSource(11)) //nolint:gosec // a test needs repeatable values.
	sets := []string{noEscapes + "-_.~+=", noEscapes + "-_.~+=!<>&;,$#@"}
	for round := range 200 {
		key := randomKey(rnd, noEscapes, 4) + randomKey(rnd, sets[round%2], 8+rnd.Intn(30))
		for _, browser := range []bool{false, true} {
			m := maskOf(key, nil)
			if browser {
				m = &mask{}
				m.addBrowser([]realPair{{real: key, held: "avs_" + strings.Repeat("Hv1x", 8)}})
			}
			size := minPartial + 1 + rnd.Intn(len(key)-minPartial)
			tail := []string{"", "\"}", " x\n"}[rnd.Intn(3)]
			var waits []time.Duration
			var cuts []int
			for left := 2 + size + len(tail); left > 0; {
				n := 1 + rnd.Intn(min(left, 12))
				left -= n
				cuts = append(cuts, n)
				// The odd microsecond: no piece comes at the very moment a
				// pause ends, where either may be first.
				waits = append(waits, time.Duration(rnd.Intn(200))*time.Millisecond+time.Microsecond)
			}
			want := ""
			for k := minPartial; k <= size; k++ {
				body := "q=" + guessOf(rnd, key, k)[:size] + tail
				if browser && strings.Contains(body, key) {
					break // only the complete value gives itself away
				}
				var steps []step
				at := 0
				for i, n := range cuts {
					steps = append(steps, step{waits[i], body[at : at+n]})
					at += n
				}
				got := ""
				for _, p := range arrive(t, m, steps...) {
					got += fmt.Sprint(p.at, shape(p.text), " ")
				}
				if want == "" {
					want = got
				}
				if got != want {
					t.Fatalf("key %q browser %v, %d bytes right in %q cut %v %v:\n%s\nwant\n%s", key, browser, k, body, cuts, waits, got, want)
				}
			}
		}
	}
}

// TestMaskPauseThroughServer: a server that sends a prompt without a line end
// and then waits is seen at once, and the end of the run ends the wait.
func TestMaskPauseThroughServer(t *testing.T) {
	hold := make(chan struct{})
	c := newCerts(t)
	up := &upstream{cert: &c.good, write: func(w io.Writer, _ *http.Request) {
		_, _ = io.WriteString(w, "HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\nPassword")
		<-hold
	}}
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.srv.maskPause = maskPause
	e.start(wire.ModeAllowlist)
	conn := e.open(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	_ = conn.SetReadDeadline(time.Now().Add(time.Minute))
	var seen []byte
	buf := make([]byte, 4096)
	for !strings.HasSuffix(string(seen), "\r\n\r\nPassword") {
		n, err := conn.Read(buf)
		if err != nil {
			t.Fatalf("%v after %q", err, seen)
		}
		seen = append(seen, buf[:n]...)
	}
	e.send(wire.Stop{})
	select {
	case <-e.runErr:
	case <-time.After(time.Minute):
		t.Error("the run did not end while the answer waited")
	}
	close(hold)
	up.wg.Wait()
}

// cardMask masks one card number of the agent browser.
func cardMask(card string) *mask {
	m := &mask{}
	m.addBrowser([]realPair{{real: card, held: "9876 5432 1098 7654", exact: true}})
	return m
}

// TestMaskCardOverPause (negative): a card number in any form, whose parts come
// with pauses between them, shows at most 7 digits; it is sent as soon as it is
// complete, and text that is no card goes out after the pause.
func TestMaskCardOverPause(t *testing.T) {
	for _, card := range []string{"4111111111111111", "4111 1111 1111 1111", "4111-1111-1111-1111"} {
		m := cardMask(card)
		for i, enc := range encoders {
			form := enc(card)
			for k := 1; k < len(form); k++ {
				got := arrive(t, m, step{0, "Nr. " + form[:k]}, step{time.Second, form[k:]}, step{time.Hour, "."})
				rest, _ := strings.CutPrefix(strings.TrimSuffix(joined(got), "."), "Nr. ")
				shown := strings.TrimRight(rest, "*")
				if strings.NewReplacer("+", " ", "%20", " ").Replace(rest) != "9876 5432 1098 7654" && (len(rest) != len(form) || !strings.HasPrefix(form, shown) || digits(shown) > 7) {
					t.Fatalf("form %d of %q with a pause at %d: %+v", i, card, k, got)
				}
				if last := got[len(got)-1]; last.text != "." {
					t.Fatalf("form %d of %q with a pause at %d waits though complete: %+v", i, card, k, got)
				}
			}
		}
		for _, text := range []string{"PIN 1234567", "Password: ", "card 41111111x", "Hello 12 34"} {
			if got := arrive(t, m, step{0, text}, step{time.Hour, "\n"}); joined(got[:len(got)-1]) != text || got[len(got)-2].at > 100*time.Millisecond {
				t.Fatalf("%q waits: %+v", text, got)
			}
		}
	}
	// Without a card nothing waits past the pause.
	if got := arrive(t, maskOf(guessableID, nil), step{0, "4111 1111 1111 111"}, step{time.Hour, "\n"}); got[len(got)-1].text != "\n" {
		t.Fatalf("without a card: %+v", got)
	}
}

// digits counts the digits of a card in s, not those of an escaped space.
func digits(s string) int {
	n := 0
	for _, c := range strings.TrimSuffix(strings.ReplaceAll(s, "%20", ""), "%2") {
		if c >= '0' && c <= '9' {
			n++
		}
	}
	return n
}

// TestMaskCardWaitTellsNothing (negative): what waits, and how long, is the
// same however many digits of a guess are right.
func TestMaskCardWaitTellsNothing(t *testing.T) {
	rnd := rand.New(rand.NewSource(5)) //nolint:gosec // a test needs repeatable values.
	for range 150 {
		card := randomKey(rnd, "0123456789", 16)
		if rnd.Intn(2) == 0 {
			card = card[:4] + " " + card[4:8] + " " + card[8:12] + " " + card[12:]
		}
		m := cardMask(card)
		size := 1 + rnd.Intn(len(card))
		tail := []string{"", ".", " y\n", " 77"}[rnd.Intn(4)]
		var cuts []int
		var waits []time.Duration
		for left := 2 + size + len(tail); left > 0; {
			n := 1 + rnd.Intn(min(left, 9))
			left -= n
			cuts = append(cuts, n)
			waits = append(waits, time.Duration(rnd.Intn(200))*time.Millisecond+time.Microsecond)
		}
		want := ""
		for k := 0; k <= size; k++ {
			b := []byte(card)
			for i := k; i < len(b); i++ {
				if b[i] != ' ' {
					b[i] = '0' + (b[i]-'0'+1+byte(rnd.Intn(9)))%10
				}
			}
			body := "q=" + string(b[:size]) + tail
			if strings.Contains(body, card) {
				break // only the complete number gives itself away
			}
			var steps []step
			at := 0
			for i, n := range cuts {
				steps = append(steps, step{waits[i], body[at : at+n]})
				at += n
			}
			// Two pieces of the same instant are one: whether the reader gives them together is
			// a matter of the scheduler.
			got := ""
			last := time.Duration(-1)
			for _, p := range arrive(t, m, steps...) {
				if p.at != last {
					got += fmt.Sprint(" ", p.at)
					last = p.at
				}
				got += shape(p.text)
			}
			if want == "" {
				want = got
			}
			if got != want {
				t.Fatalf("card %q, %d digits right in %q cut %v %v:\n%s\nwant\n%s", card, k, body, cuts, waits, got, want)
			}
		}
	}
}

// TestWebSocketKeyOverMessages (negative): a key split over two messages, at
// every place and with a ping between them, shows at most its head less one
// byte.
func TestWebSocketKeyOverMessages(t *testing.T) {
	const key = "dGhlIHNhbXBsZSBub25jZQ=="
	c := newCerts(t)
	at := 0
	up := &upstream{cert: &c.good, answer: func(r *http.Request, _ []byte) string {
		sum := sha1.Sum([]byte(r.Header.Get("Sec-WebSocket-Key") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")) //nolint:gosec // RFC 6455.
		sec := strings.TrimPrefix(r.Header.Get("Authorization"), apiPrefix)
		frame := func(op byte, p string) string { return string([]byte{op, byte(len(p))}) + p }
		return "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: " +
			base64.StdEncoding.EncodeToString(sum[:]) + "\r\n\r\n" +
			frame(0x81, "a "+sec[:at]) + frame(0x89, "ping") + frame(0x81, sec[at:]+" b")
	}}
	start := testStart(wire.ModeAllowlist)
	start.Policy.Rules[0].WebSocket = true
	e := newEnv(t, up, envOptions{roots: c.roots})
	cfg := testConfig()
	cfg.Credentials[0].Secret = wire.NewSecret([]byte(guessableID))
	e.send(cfg)
	e.send(start)
	for deadline := time.Now().Add(time.Minute); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("injector did not start")
		}
	}
	for at = 1; at < len(guessableID); at++ {
		out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot),
			"GET /v1/ws HTTP/1.1\r\nhost: "+apiHost+"\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-key: "+key+
				"\r\nsec-websocket-version: 13\r\nauthorization: "+apiPrefix+apiPlaceholder+"\r\n\r\n")
		first := guessableID[:min(at, minPartial-1)]
		if at >= minPartial {
			first = strings.Repeat("*", at)
		}
		want := "a " + first + "\x89\x04ping\x81" + string(rune(len(guessableID)-at+2)) + strings.Repeat("*", len(guessableID)-at) + " b"
		if !strings.HasSuffix(out, want) {
			t.Errorf("split at %d: no %q at the end of %q", at, want, out)
		}
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}
