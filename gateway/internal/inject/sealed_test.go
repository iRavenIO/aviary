package inject

import (
	"bytes"
	"crypto/hpke"
	"encoding/base64"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const sealedFor = `{"name":"` + apiSlot + `","use":{"format":"` + apiPrefix + `{secret}","header":"authorization","hosts":["` + apiHost + `"],"variable":"KEY"}}`

func infoFor(run, secret string) string {
	return sealInfo + `{"run_id":"` + run + `","secret":` + secret + `}`
}

// sealTo does what a client does.
func sealTo(t *testing.T, key wire.SealingKey, info, value string) (enc, text string) {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(key.Public)
	if err != nil {
		t.Fatal(err)
	}
	public, err := hpke.MLKEM1024P384().NewPublicKey(raw)
	if err != nil {
		t.Fatal(err)
	}
	out, err := hpke.Seal(public, hpke.HKDFSHA384(), hpke.AES256GCM(), []byte(info), []byte(value))
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(out[:wire.SealingKeyBytes]), base64.StdEncoding.EncodeToString(out[wire.SealingKeyBytes:])
}

func sealedWith(t *testing.T) (*sealed, wire.SealingKey) {
	t.Helper()
	s := &sealed{run: testRunID}
	key, err := s.makeKey()
	if err != nil {
		t.Fatal(err)
	}
	return s, key
}

func TestASealedValueOpensForItsRunAndItsSecretOnly(t *testing.T) {
	other := func(was, now string) string { return strings.Replace(sealedFor, was, now, 1) }
	for name, c := range map[string]struct {
		info, value string
		opened      bool
	}{
		"its own":         {infoFor(testRunID, sealedFor), secretMarker, true},
		"another run":     {infoFor("run_01BX5ZZKBKACTAV9WEVGEMMVRZ", sealedFor), secretMarker, false},
		"another name":    {infoFor(testRunID, other(apiSlot, "other")), secretMarker, false},
		"another host":    {infoFor(testRunID, other(apiHost, "evil.example.test")), secretMarker, false},
		"another header":  {infoFor(testRunID, other("authorization", "x-key")), secretMarker, false},
		"another format":  {infoFor(testRunID, other(apiPrefix, "")), secretMarker, false},
		"no binding":      {"", secretMarker, false},
		"a line end":      {infoFor(testRunID, sealedFor), secretMarker + "\r\nx-evil: 1", false},
		"too short":       {infoFor(testRunID, sealedFor), "1234567", false},
		"with a space":    {infoFor(testRunID, sealedFor), "two words", false},
		"larger than any": {infoFor(testRunID, sealedFor), strings.Repeat("a", wire.MaxCredentialBytes+1), false},
	} {
		t.Run(name, func(t *testing.T) {
			s, key := sealedWith(t)
			enc, text := sealTo(t, key, c.info, c.value)
			got, err := s.take(wire.SealedSecret{For: sealedFor, Enc: enc, Ciphertext: text})
			if err != nil || got != (wire.SecretOpened{Slot: apiSlot, Opened: c.opened}) {
				t.Errorf("%+v, %v", got, err)
			}
			if _, held := s.held[apiSlot]; held != c.opened {
				t.Error("held is", held)
			}
		})
	}
}

// A value for a way to sign in goes where the definition says, and a secret that names both is refused.
func TestASealedValueForASignIn(t *testing.T) {
	const about = `{"name":"model","use":{"choice":"api-key","slot":"maker"}}`
	s, key := sealedWith(t)
	s.ways = map[SignIn]SignInUse{{"maker", "api-key"}: {Host: apiHost, Header: "X-Api-Key", Format: "{secret}"}}
	enc, text := sealTo(t, key, infoFor(testRunID, about), secretMarker)
	got, err := s.take(wire.SealedSecret{For: about, Enc: enc, Ciphertext: text})
	if err != nil || !got.Opened {
		t.Fatal(got, err)
	}
	if v := s.held["model"]; v.host != apiHost || v.header != "x-api-key" || v.prefix != "" || string(v.value) != secretMarker {
		t.Errorf("it goes to %q with %q", v.host, v.header)
	}
	for name, bad := range map[string]string{
		"another slot":     `{"name":"model","use":{"choice":"api-key","slot":"other"}}`,
		"no choice":        `{"name":"model","use":{"slot":"maker"}}`,
		"a host beside it": `{"name":"model","use":{"choice":"api-key","hosts":["evil.example.test"],"slot":"maker"}}`,
	} {
		if _, err := s.take(wire.SealedSecret{For: bad, Enc: enc, Ciphertext: text}); !errors.Is(err, ErrControlFrame) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// No definition knows the host of a model gateway, so the one who seals the value names it.
func TestASealedValueForAModelGateway(t *testing.T) {
	const about = `{"name":"model","use":{"choice":"gateway-key","hosts":["models.example.test"],"slot":"maker"}}`
	s, key := sealedWith(t)
	s.ways = map[SignIn]SignInUse{{"maker", "gateway-key"}: {Header: "Authorization", Format: "Bearer {secret}", Named: true}}
	enc, text := sealTo(t, key, infoFor(testRunID, about), secretMarker)
	got, err := s.take(wire.SealedSecret{For: about, Enc: enc, Ciphertext: text})
	if err != nil || !got.Opened {
		t.Fatal(got, err)
	}
	if v := s.held["model"]; v.host != "models.example.test" || v.header != "authorization" || v.prefix != "Bearer " {
		t.Errorf("it goes to %q with %q", v.host, v.header)
	}
	if s.fits(&state{slotHost: map[string]string{"model": "models.example.test"}}) != nil || s.fits(&state{slotHost: map[string]string{"model": apiHost}}) == nil {
		t.Error("the rules may send it elsewhere")
	}
	other := strings.Replace(about, "models", "evil", 1)
	if got, err := s.take(wire.SealedSecret{For: other, Enc: enc, Ciphertext: text}); err != nil || got.Opened {
		t.Errorf("another host: %+v, %v", got, err)
	}
	for name, bad := range map[string]string{
		"no host":   `{"name":"model","use":{"choice":"gateway-key","slot":"maker"}}`,
		"two hosts": `{"name":"model","use":{"choice":"gateway-key","hosts":["models.example.test","b.example.test"],"slot":"maker"}}`,
		"a header":  `{"name":"model","use":{"choice":"gateway-key","header":"cookie","hosts":["models.example.test"],"slot":"maker"}}`,
	} {
		if _, err := s.take(wire.SealedSecret{For: bad, Enc: enc, Ciphertext: text}); !errors.Is(err, ErrControlFrame) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestASealedValueOfAnotherKeyDoesNotOpen(t *testing.T) {
	s, _ := sealedWith(t)
	_, foreign := sealedWith(t)
	enc, text := sealTo(t, foreign, infoFor(testRunID, sealedFor), secretMarker)
	if got, err := s.take(wire.SealedSecret{For: sealedFor, Enc: enc, Ciphertext: text}); err != nil || got.Opened {
		t.Errorf("%+v, %v", got, err)
	}
}

func TestAWrongValueKeepsTheOneBeforeAndAGoodOneWipesIt(t *testing.T) {
	s, key := sealedWith(t)
	put := func(info, value string) bool {
		enc, text := sealTo(t, key, info, value)
		got, err := s.take(wire.SealedSecret{For: sealedFor, Enc: enc, Ciphertext: text})
		if err != nil {
			t.Fatal(err)
		}
		return got.Opened
	}
	good := infoFor(testRunID, sealedFor)
	if !put(good, "the-first-key") || put("", "the-second-key") || string(s.held[apiSlot].value) != "the-first-key" {
		t.Fatal("a value that did not open took the place of one that did")
	}
	first := s.held[apiSlot].value
	if !put(good, "the-third-key") || string(s.held[apiSlot].value) != "the-third-key" {
		t.Fatal("the later value is not held")
	}
	if !bytes.Equal(first, make([]byte, len("the-first-key"))) {
		t.Error("the value that was replaced is not wiped")
	}
}

func TestTheKeeperSendsSecretsInTheirForm(t *testing.T) {
	s, key := sealedWith(t)
	for name, about := range map[string]string{
		"no JSON": `{`, "two values": sealedFor + sealedFor, "another member": `{"more":1,"name":"api","use":{"hosts":["a.example"]}}`,
		"no host": `{"name":"api","use":{}}`, "two hosts": `{"name":"api","use":{"hosts":["a.example","b.example"]}}`,
		"a pattern": `{"name":"api","use":{"hosts":["*.example.test"]}}`, "an address": `{"name":"api","use":{"hosts":["192.0.2.1"]}}`,
		"no name": `{"name":"","use":{"hosts":["a.example"]}}`, "text after": `{"name":"api","use":{"format":"{secret}x","hosts":["a.example"]}}`,
	} {
		enc, text := sealTo(t, key, infoFor(testRunID, about), secretMarker)
		if _, err := s.take(wire.SealedSecret{For: about, Enc: enc, Ciphertext: text}); !errors.Is(err, ErrControlFrame) || strings.Contains(err.Error(), secretMarker) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := s.makeKey(); !errors.Is(err, ErrControlFrame) {
		t.Errorf("a second key: %v", err)
	}
	if _, err := (&sealed{run: testRunID}).take(wire.SealedSecret{For: sealedFor}); !errors.Is(err, ErrControlFrame) {
		t.Errorf("a value before the key: %v", err)
	}
}

// answered waits for the next record of the injector.
func answered(t *testing.T, r *wire.Reader) wire.Message {
	t.Helper()
	m, err := wire.ReadMessage(r, wire.RecordChannel)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// sealedEnv is an injector of a keeper that holds a sealed value for the api slot.
func sealedEnv(t *testing.T, up *upstream) *env {
	t.Helper()
	o := envOptions{sealing: true}
	if up != nil {
		c := newCerts(t)
		up.cert, o.roots = &c.good, c.roots
	}
	e := newEnv(t, up, o)
	next := func(after int) *wire.Reader {
		for until := time.Now().Add(20 * time.Second); len(e.records.Bytes()) <= after; time.Sleep(time.Millisecond) {
			if time.Now().After(until) {
				t.Fatal("no answer")
			}
		}
		return wire.NewReader(bytes.NewReader(e.records.Bytes()[after:]))
	}
	e.send(wire.MakeSealingKey{})
	key := answered(t, next(0)).(wire.SealingKey)
	enc, text := sealTo(t, key, infoFor(testRunID, sealedFor), oddSecret)
	before := len(e.records.Bytes())
	e.send(wire.SealedSecret{For: sealedFor, Enc: enc, Ciphertext: text})
	if got := answered(t, next(before)); got != (wire.SecretOpened{Slot: apiSlot, Opened: true}) {
		t.Fatalf("%+v", got)
	}
	return e
}

func TestASealedValueGoesIntoARequest(t *testing.T) {
	up := &upstream{answer: func(r *http.Request, _ []byte) string {
		v := strings.TrimPrefix(r.Header.Get("Authorization"), apiPrefix)
		return "HTTP/1.1 200 OK\r\ncontent-length: " + itoa(len(v)) + "\r\n\r\n" + v
	}}
	e := sealedEnv(t, up)
	e.send(givenConfig())
	e.send(testStart(wire.ModeAllowlist))
	for until := time.Now().Add(20 * time.Second); e.srv.st.Load() == nil; time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatal("injector did not start")
		}
	}
	out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
	held := e.srv.slots[apiSlot].secret
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if status(t, out) != 200 || !strings.Contains(up.got(), "authorization: "+apiPrefix+oddSecret+"\r\n") {
		t.Fatal("the value is not in the request")
	}
	noOddSecret(t, e)
	if !bytes.Equal(held, make([]byte, len(oddSecret))) {
		t.Error("the value is not wiped at the end")
	}
}

func TestASealedValueEndsTheRunWhenItsSlotIsAnother(t *testing.T) {
	config := func(change func(*wire.GivenCredential)) wire.InjectorConfig {
		c := givenConfig()
		change(&c.Given[0])
		return c
	}
	same := func(*wire.GivenCredential) {}
	moved := testStart(wire.ModeAllowlist)
	moved.Policy.Rules[0].Host = "evil.example.test"
	unused := testStart(wire.ModeAllowlist)
	unused.Policy.Rules[0].Credential = ""
	for name, c := range map[string]struct {
		config wire.InjectorConfig
		start  *wire.Start
	}{
		"another header":     {config(func(g *wire.GivenCredential) { g.Header = "x-other" }), nil},
		"another prefix":     {config(func(g *wire.GivenCredential) { g.Prefix = "" }), nil},
		"another slot":       {config(func(g *wire.GivenCredential) { g.Slot = "other" }), nil},
		"another host":       {config(same), &moved},
		"no rule for a host": {config(same), &unused},
	} {
		t.Run(name, func(t *testing.T) {
			e := sealedEnv(t, nil)
			e.send(c.config)
			if c.start != nil {
				e.send(*c.start)
			}
			select {
			case err := <-e.runErr:
				if !errors.Is(err, ErrControlFrame) || strings.Contains(err.Error(), oddSecret) {
					t.Fatalf("err %v", err)
				}
				noOddSecret(t, e)
			case <-time.After(20 * time.Second):
				t.Fatal("the start was not refused")
			}
		})
	}
}

func TestOnlyTheInjectorOfAKeeperMakesAKey(t *testing.T) {
	e := newEnv(t, nil, envOptions{})
	e.send(wire.MakeSealingKey{})
	if err := <-e.runErr; !errors.Is(err, ErrConfigFirst) || len(e.records.Bytes()) != 0 {
		t.Errorf("%v", err)
	}
}
