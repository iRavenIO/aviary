package wire

import (
	"bytes"
	"crypto/elliptic"
	"encoding/base64"
	"errors"
	"strings"
	"testing"
)

func TestRoundTripEveryType(t *testing.T) {
	seen := map[Type]bool{}
	for _, m := range samples(t) {
		payload, err := Encode(m)
		if err != nil {
			t.Fatalf("%s: encode: %v", m.Type(), err)
		}
		got, err := Decode(ChannelOf(m.Type()), payload)
		if err != nil {
			t.Fatalf("%s: decode: %v", m.Type(), err)
		}
		again, err := Encode(got)
		if err != nil || !bytes.Equal(payload, again) {
			t.Fatalf("%s: re-encode differs (%v)", m.Type(), err)
		}
		seen[m.Type()] = true
	}
	for typ := range registry {
		if !seen[typ] {
			t.Errorf("no sample of %s", typ)
		}
	}
}

func TestSecretsSurviveTheWire(t *testing.T) {
	ca := fixtureCA(t)
	payload, err := Encode(CAKey{Certificate: ca.certPEM, Key: NewSecret(ca.keyDER)})
	if err != nil {
		t.Fatal(err)
	}
	m, err := DecodeControl(payload)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(m.(CAKey).Key.Reveal(), ca.keyDER) {
		t.Fatal("CA key changed on the wire")
	}
	payload, err = Encode(InjectorConfig{Credentials: []Credential{sampleCredential()}})
	if err != nil {
		t.Fatal(err)
	}
	m, err = DecodeControl(payload)
	if err != nil {
		t.Fatal(err)
	}
	if got := string(m.(InjectorConfig).Credentials[0].Secret.Reveal()); got != marker {
		t.Fatal("credential changed on the wire")
	}
}

func TestChannelsAreSeparate(t *testing.T) {
	for _, m := range samples(t) {
		payload, err := Encode(m)
		if err != nil {
			t.Fatal(err)
		}
		other := ControlChannel
		if ChannelOf(m.Type()) == ControlChannel {
			other = RecordChannel
		}
		if _, err := Decode(other, payload); !errors.Is(err, ErrWrongChannel) {
			t.Fatalf("%s on the wrong channel: got %v", m.Type(), err)
		}
	}
}

func TestDecodeRefusesOversizePayload(t *testing.T) {
	if _, err := DecodeControl(make([]byte, MaxFrameBytes+1)); !errors.Is(err, ErrFrameTooLarge) {
		t.Fatal(err)
	}
	// Encode refuses a message whose payload would not fit one frame.
	names := make([]string, MaxNames)
	for i := range names {
		names[i] = strings.Repeat("a", 63) + "." + strings.Repeat("b", 63) + "." + strings.Repeat("c", 63) + "." + strings.Repeat("d", 61)
	}
	if _, err := Encode(Start{Mode: ModeOpen, Names: names}); !errors.Is(err, ErrFrameTooLarge) {
		t.Fatalf("got %v, want ErrFrameTooLarge", err)
	}
}

func TestValidationRefusals(t *testing.T) {
	ca := fixtureCA(t)
	other := makeCA(t, true, elliptic.P256())
	notCA := makeCA(t, false, elliptic.P256())
	p384 := makeCA(t, true, elliptic.P384())
	rule := func(f func(*Rule)) Message { r := sampleRule(); f(&r); return AllowRule{Rule: r} }
	cred := func(f func(*Credential)) Message {
		c := sampleCredential()
		f(&c)
		return InjectorConfig{Credentials: []Credential{c}}
	}
	ex := func(f func(*Exchange)) Message {
		e := Exchange{ID: 1, ConnectionID: 1, Ts: 1, Method: "GET", Host: "a.example", Path: "/", Decision: DecisionAllowed}
		f(&e)
		return e
	}
	conn := func(f func(*Connection)) Message {
		c := Connection{ID: 1, StartTs: 1, Protocol: "https", Visibility: VisibilityInspected, Status: StatusCompleted}
		f(&c)
		return c
	}
	cases := map[string]Message{
		"bad mode":                 Start{Mode: "closed"},
		"name with a space":        Start{Mode: ModeOpen, Names: []string{"a b"}},
		"too many names":           Start{Mode: ModeOpen, Names: make([]string, MaxNames+1)},
		"duplicate rule id":        Start{Mode: ModeOpen, Policy: Policy{Rules: []Rule{sampleRule(), sampleRule()}}},
		"cidr with host bits":      Start{Mode: ModeOpen, Policy: Policy{AllowPrivate: []string{"10.0.0.1/8"}}},
		"cidr not a cidr":          InjectorConfig{AllowPrivate: []string{"10.0.0.1"}},
		"tcp rule":                 rule(func(r *Rule) { r.Protocol = "tcp" }),
		"rule id upper case":       rule(func(r *Rule) { r.ID = "Anthropic" }),
		"rule host with slash":     rule(func(r *Rule) { r.Host = "a.example/x" }),
		"rule host too long":       rule(func(r *Rule) { r.Host = strings.Repeat("a.", 127) + "aa" }),
		"rule port 70000":          rule(func(r *Rule) { r.Port = 70000 }),
		"rule method lower":        rule(func(r *Rule) { r.Methods = []string{"get"} }),
		"rule path relative":       rule(func(r *Rule) { r.Paths = []string{"v1"} }),
		"rule path ** in middle":   rule(func(r *Rule) { r.Paths = []string{"/**/x"} }),
		"rule negative max":        rule(func(r *Rule) { r.MaxRequestBytes = -1 }),
		"stop reason newline":      Stop{Reason: "a\nb"},
		"stop reason too long":     Stop{Reason: strings.Repeat("a", MaxReasonBytes+1)},
		"secret with CR LF":        cred(func(c *Credential) { c.Secret = NewSecret([]byte(marker + "\r\nx-evil: 1")) }),
		"secret with NUL":          cred(func(c *Credential) { c.Secret = NewSecret([]byte(marker + "\x00")) }),
		"secret empty":             cred(func(c *Credential) { c.Secret = Secret{} }),
		"secret too long":          cred(func(c *Credential) { c.Secret = NewSecret(bytes.Repeat([]byte("a"), MaxCredentialBytes+1)) }),
		"secret equals holder":     cred(func(c *Credential) { c.Secret = NewSecret([]byte(c.Placeholder)) }),
		"header with colon":        cred(func(c *Credential) { c.Header = "x-api-key:" }),
		"header missing":           cred(func(c *Credential) { c.Header = "" }),
		"prefix with CR":           cred(func(c *Credential) { c.Prefix = "Bearer\r" }),
		"basic with header":        cred(func(c *Credential) { c.Kind = CredentialBasic }),
		"unknown kind":             cred(func(c *Credential) { c.Kind = "cookie" }),
		"placeholder short":        cred(func(c *Credential) { c.Placeholder = "avx_ph_x" }),
		"placeholder space":        cred(func(c *Credential) { c.Placeholder = "avx_ph_anthropic 0123456789" }),
		"duplicate slot":           InjectorConfig{Credentials: []Credential{sampleCredential(), sampleCredential()}},
		"ca key empty":             CAKey{Certificate: ca.certPEM},
		"ca key not matching cert": CAKey{Certificate: ca.certPEM, Key: NewSecret(other.keyDER)},
		"ca cert not a CA":         CAKey{Certificate: notCA.certPEM, Key: NewSecret(notCA.keyDER)},
		"ca P-384":                 CAKey{Certificate: p384.certPEM, Key: NewSecret(p384.keyDER)},
		"ca key garbage":           CAKey{Certificate: ca.certPEM, Key: NewSecret([]byte(marker))},
		"ca two certificates":      CAKey{Certificate: ca.certPEM + ca.certPEM, Key: NewSecret(ca.keyDER)},
		"ca cert garbage":          CAKey{Certificate: "x", Key: NewSecret(ca.keyDER)},
		"connection id zero":       conn(func(c *Connection) { c.ID = 0 }),
		"connection end before":    conn(func(c *Connection) { c.StartTs, c.EndTs = 10, 5 }),
		"connection protocol":      conn(func(c *Connection) { c.Protocol = "quic" }),
		"connection visibility":    conn(func(c *Connection) { c.Visibility = "hidden" }),
		"connection status":        conn(func(c *Connection) { c.Status = "timed out" }),
		"connection address":       conn(func(c *Connection) { c.Address = "::ffff:127.0.0.1%en0" }),
		"connection address form":  conn(func(c *Connection) { c.Address = "010.0.0.1" }),
		"connection count > 2^53":  conn(func(c *Connection) { c.BytesUp = MaxSafeInteger + 1 }),
		"connection sni pattern":   conn(func(c *Connection) { c.SNI = "*.example.com" }),
		"exchange status 600":      ex(func(e *Exchange) { e.Status = 600 }),
		"exchange status 99":       ex(func(e *Exchange) { e.Status = 99 }),
		"exchange blocked no why":  ex(func(e *Exchange) { e.Decision = DecisionBlocked }),
		"exchange decision":        ex(func(e *Exchange) { e.Decision = "maybe" }),
		"exchange path absolute":   ex(func(e *Exchange) { e.Path = "http://a.example/" }),
		"exchange path CR":         ex(func(e *Exchange) { e.Path = "/a\rb" }),
		"exchange path too long":   ex(func(e *Exchange) { e.Path = "/" + strings.Repeat("a", MaxPathBytes) }),
		"exchange method":          ex(func(e *Exchange) { e.Method = "G T" }),
		"exchange host empty":      ex(func(e *Exchange) { e.Host = "" }),
		"exchange connection zero": ex(func(e *Exchange) { e.ConnectionID = 0 }),
		"exchange ts zero":         ex(func(e *Exchange) { e.Ts = 0 }),
		"drop kind form":           DropCounters{Counters: []DropCounter{{Kind: "IPv6"}}},
		"drop kind duplicate":      DropCounters{Counters: []DropCounter{{Kind: "ipv6"}, {Kind: "ipv6"}}},
		"drop too many":            DropCounters{Counters: make([]DropCounter, MaxDropCounters+1)},
		"drop last before first":   DropCounters{Counters: []DropCounter{{Kind: "ipv6", FirstTs: 5, LastTs: 4}}},
		"alert kind":               Alert{Ts: 1, Kind: "other", Host: "a.example", Detail: "x"},
		"alert no detail":          Alert{Ts: 1, Kind: AlertForeignCredential, Host: "a.example"},
	}
	for name, m := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := Encode(m); err == nil {
				t.Fatal("Encode accepted it")
			}
		})
	}
}

// The decoder runs the same checks: a frame built by hand that Encode would
// refuse is refused on the way in too.
func TestDecodeRunsValidation(t *testing.T) {
	ca := fixtureCA(t)
	key := base64.StdEncoding.EncodeToString(ca.keyDER)
	cert := strings.ReplaceAll(ca.certPEM, "\n", `\n`)
	cases := map[string][]byte{
		"header injection in secret": frameOf("injector-config", `{"credentials":[{"slot":"a","kind":"header","header":"x-api-key","placeholder":"avx_ph_a_0123456789abcdef","secret":"`+marker+`\r\nx: y"}],"allowPrivate":[]}`),
		"ca key not base64":          frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+marker+`!"}`),
		"ca key base64 url form":     frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+strings.NewReplacer("+", "-", "/", "_").Replace(key)+`x"}`),
		"ca key base64 truncated":    frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+key[:len(key)-2]+`"}`),
		"ca key base64 with newline": frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+key[:8]+`\n`+key[8:]+`"}`),
		"ca key too long":            frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+strings.Repeat("A", 4*MaxCAKeyBytes)+`"}`),
		"blocked without reason":     frameOf("exchange", strings.Replace(goodExchange, `"decision":"allowed"`, `"decision":"blocked"`, 1)),
	}
	for name, in := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeControl(in); err == nil {
				t.Fatal("control decoder accepted it")
			}
			if _, err := DecodeRecord(in); err == nil {
				t.Fatal("record decoder accepted it")
			}
		})
	}
	// The good CA frame, built the same way, is accepted: the cases above
	// fail for the reason they name.
	if _, err := DecodeControl(frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+key+`"}`)); err != nil {
		t.Fatal(err)
	}
}
