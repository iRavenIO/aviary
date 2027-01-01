package wire

import (
	"bytes"
	"crypto/elliptic"
	"encoding/base64"
	"errors"
	"strconv"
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
	payload, err := Encode(InjectorConfig{Credentials: []Credential{sampleCredential()}})
	if err != nil {
		t.Fatal(err)
	}
	m, err := DecodeControl(payload)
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
		"ca empty":                 CACertificate{},
		"ca too long":              CACertificate{Certificate: strings.Repeat("a", MaxCertificateBytes+1)},
		"ca cert not a CA":         CACertificate{Certificate: notCA.certPEM},
		"ca P-384":                 CACertificate{Certificate: p384.certPEM},
		"ca two certificates":      CACertificate{Certificate: ca.certPEM + other.certPEM},
		"ca cert garbage":          CACertificate{Certificate: "x"},
		"ca trailing data":         CACertificate{Certificate: ca.certPEM + "x"},
		"ca trailing newline":      CACertificate{Certificate: ca.certPEM + "\n"},
		"ca leading data":          CACertificate{Certificate: "x\n" + ca.certPEM},
		"ca private key block":     CACertificate{Certificate: strings.ReplaceAll(ca.certPEM, "CERTIFICATE", "PRIVATE KEY")},
		"ca PEM header":            CACertificate{Certificate: strings.Replace(ca.certPEM, "-----\n", "-----\nProc-Type: 4,ENCRYPTED\n\n", 1)},
		"ca bad line length":       CACertificate{Certificate: strings.Replace(ca.certPEM, "\n", "", 2)},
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
		"header injection in secret":  frameOf("injector-config", `{"credentials":[{"slot":"a","kind":"header","header":"x-api-key","placeholder":"avx_ph_a_0123456789abcdef","secret":"`+marker+`\r\nx: y"}],"allowPrivate":[],"blockRanges":0}`),
		"ca-certificate extra field":  frameOf("ca-certificate", `{"certificate":"`+cert+`","key":"`+key+`"}`),
		"ca-certificate twice":        frameOf("ca-certificate", `{"certificate":"`+cert+`","certificate":"`+cert+`"}`),
		"ca-certificate two blocks":   frameOf("ca-certificate", `{"certificate":"`+cert+cert+`"}`),
		"ca-certificate trailing":     frameOf("ca-certificate", `{"certificate":"`+cert+`x"}`),
		"ca-certificate oversized":    frameOf("ca-certificate", `{"certificate":"`+cert+strings.Repeat("A", MaxCertificateBytes)+`"}`),
		"ca-certificate not a string": frameOf("ca-certificate", `{"certificate":["`+cert+`"]}`),
		"blocked without reason":      frameOf("exchange", strings.Replace(goodExchange, `"decision":"allowed"`, `"decision":"blocked"`, 1)),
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
	// The good certificate record, built the same way, is accepted: the
	// cases above fail for the reason they name.
	if _, err := DecodeRecord(frameOf("ca-certificate", `{"certificate":"`+cert+`"}`)); err != nil {
		t.Fatal(err)
	}
}

// Ca-certificate is a record only, and the removed ca-key control
// message is an unknown type on both channels.
func TestCACertificateChannelAndCAKeyGone(t *testing.T) {
	ca := fixtureCA(t)
	cert := strings.ReplaceAll(ca.certPEM, "\n", `\n`)
	key := base64.StdEncoding.EncodeToString(ca.keyDER)
	good := frameOf("ca-certificate", `{"certificate":"`+cert+`"}`)
	m, err := DecodeRecord(good)
	if err != nil {
		t.Fatal(err)
	}
	if got := m.(CACertificate).Certificate; got != ca.certPEM {
		t.Fatal("certificate changed on the wire")
	}
	if _, err := DecodeControl(good); !errors.Is(err, ErrWrongChannel) {
		t.Fatalf("ca-certificate on the control channel: %v", err)
	}
	if ChannelOf(Type("ca-key")) != 0 {
		t.Fatal("ca-key is still a known type")
	}
	old := frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+key+`"}`)
	for _, ch := range []Channel{ControlChannel, RecordChannel} {
		_, err := Decode(ch, old)
		if !errors.Is(err, ErrUnknownType) {
			t.Fatalf("ca-key on channel %d: %v", ch, err)
		}
		assertNoSecret(t, "ca-key error", err.Error())
	}
}

func TestSetCredential(t *testing.T) {
	// Round trip, with the secret intact, and the exact wire form.
	payload, err := Encode(SetCredential{Slot: "anthropic", Secret: NewSecret([]byte(marker))})
	if err != nil {
		t.Fatal(err)
	}
	want := `{"version":1,"type":"set-credential","body":{"slot":"anthropic","secret":"` + marker + `"}}`
	if string(payload) != want {
		t.Fatalf("wire form %s", payload)
	}
	m, err := DecodeControl(payload)
	if err != nil {
		t.Fatal(err)
	}
	sc := m.(SetCredential)
	if sc.Slot != "anthropic" || string(sc.Secret.Reveal()) != marker {
		t.Fatal("set-credential changed on the wire")
	}
	sc.Wipe()
	if bytes.Contains(sc.Secret.Reveal(), []byte(marker)) {
		t.Fatal("Wipe left the secret")
	}
	WipeMessage(m)

	// A control message only.
	if _, err := DecodeRecord(frameOf("set-credential", `{"slot":"a","secret":"x"}`)); !errors.Is(err, ErrWrongChannel) {
		t.Fatalf("set-credential on the record channel: %v", err)
	}
	if ChannelOf(TypeSetCredential) != ControlChannel {
		t.Fatal("set-credential is not a control message")
	}

	// The limits of a credential entry of injector-config.
	if _, err := DecodeControl(frameOf("set-credential", `{"slot":"a","secret":"`+strings.Repeat("x", MaxCredentialBytes)+`"}`)); err != nil {
		t.Fatalf("a secret of the maximum length refused: %v", err)
	}
	bad := map[string]string{
		"empty secret":     `{"slot":"a","secret":""}`,
		"long secret":      `{"slot":"a","secret":"` + strings.Repeat("x", MaxCredentialBytes+1) + `"}`,
		"control byte":     `{"slot":"a","secret":"ab\u0001"}`,
		"new line":         `{"slot":"a","secret":"ab\n"}`,
		"non ASCII":        `{"slot":"a","secret":"café"}`,
		"missing secret":   `{"slot":"a"}`,
		"missing slot":     `{"secret":"x"}`,
		"empty slot":       `{"slot":"","secret":"x"}`,
		"bad slot":         `{"slot":"A B","secret":"x"}`,
		"long slot":        `{"slot":"` + strings.Repeat("a", MaxIdentifierBytes+1) + `","secret":"x"}`,
		"extra field":      `{"slot":"a","secret":"x","placeholder":"avx_ph_a_0123456789abcdef"}`,
		"secret not text":  `{"slot":"a","secret":1}`,
		"null secret":      `{"slot":"a","secret":null}`,
		"duplicate secret": `{"slot":"a","secret":"x","secret":"y"}`,
	}
	for name, body := range bad {
		if _, err := DecodeControl(frameOf("set-credential", body)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for _, m := range []SetCredential{
		{Slot: "a"},
		{Slot: "a", Secret: NewSecret([]byte(strings.Repeat("x", MaxCredentialBytes+1)))},
		{Slot: "a", Secret: NewSecret([]byte("a\x7f"))},
		{Slot: "", Secret: NewSecret([]byte("x"))},
	} {
		if _, err := Encode(m); err == nil {
			t.Errorf("encoded a bad set-credential (slot %q, %d bytes)", m.Slot, m.Secret.Len())
		}
	}
}

func sampleGiven() GivenCredential {
	return GivenCredential{Slot: "model", Header: "x-api-key", Placeholder: "avx_ph_model_0123456789abcdef"}
}

// TestInjectorConfigMacFrame: a frame without a given slot is byte for byte the
// one that was sent before there were any.
func TestInjectorConfigMacFrame(t *testing.T) {
	want := `{"version":1,"type":"injector-config","body":{"credentials":[{"slot":"anthropic","kind":"header","header":"x-api-key","placeholder":"avx_ph_anthropic_0123456789abcdef","secret":"` + marker + `"}],"allowPrivate":[],"blockRanges":0}}`
	for _, m := range []InjectorConfig{
		{Credentials: []Credential{sampleCredential()}},
		{Credentials: []Credential{sampleCredential()}, Given: []GivenCredential{}},
	} {
		got, err := Encode(m)
		if err != nil || string(got) != want {
			t.Fatalf("frame changed: %d bytes, want %d, error %v", len(got), len(want), err)
		}
	}
}

func TestInjectorConfigGiven(t *testing.T) {
	g := sampleGiven()
	g.Prefix = "Bearer "
	p, err := Encode(InjectorConfig{Given: []GivenCredential{g}})
	if err != nil {
		t.Fatal(err)
	}
	m, err := DecodeControl(p)
	if err != nil || len(m.(InjectorConfig).Given) != 1 || m.(InjectorConfig).Given[0] != g {
		t.Fatalf("round trip: %v %v", m, err)
	}

	one := func(f func(*GivenCredential)) InjectorConfig {
		g := sampleGiven()
		f(&g)
		return InjectorConfig{Given: []GivenCredential{g}}
	}
	other := sampleGiven()
	other.Slot, other.Placeholder = "other", "avx_ph_other_0123456789abcdef"
	sameSlot, sameHolder := other, other
	sameSlot.Slot, sameHolder.Placeholder = "model", sampleGiven().Placeholder
	many := InjectorConfig{Credentials: []Credential{sampleCredential()}}
	for i := 0; i < MaxCredentials; i++ {
		g := sampleGiven()
		g.Slot = "m" + strconv.Itoa(i)
		g.Placeholder += strconv.Itoa(i)
		many.Given = append(many.Given, g)
	}
	held := sampleGiven()
	held.Slot = "anthropic"
	cred := sampleGiven()
	cred.Placeholder = sampleCredential().Placeholder
	for name, m := range map[string]InjectorConfig{
		"slot with a point":         one(func(g *GivenCredential) { g.Slot = "files.git" }),
		"slot with a slash":         one(func(g *GivenCredential) { g.Slot = "../model" }),
		"slot empty":                one(func(g *GivenCredential) { g.Slot = "" }),
		"header missing":            one(func(g *GivenCredential) { g.Header = "" }),
		"header with colon":         one(func(g *GivenCredential) { g.Header = "x-api-key:" }),
		"prefix with CR":            one(func(g *GivenCredential) { g.Prefix = "Bearer\r" }),
		"placeholder short":         one(func(g *GivenCredential) { g.Placeholder = "avx_ph_x" }),
		"placeholder space":         one(func(g *GivenCredential) { g.Placeholder = "avx_ph_model 0123456789" }),
		"two of one slot":           {Given: []GivenCredential{sampleGiven(), sameSlot}},
		"two of one placeholder":    {Given: []GivenCredential{sampleGiven(), sameHolder}},
		"slot of a credential":      {Credentials: []Credential{sampleCredential()}, Given: []GivenCredential{held}},
		"placeholder of credential": {Credentials: []Credential{sampleCredential()}, Given: []GivenCredential{cred}},
		"too many together":         many,
	} {
		if err := m.Validate(); !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: accepted: %v", name, err)
		}
	}
	// A value can never ride in a given entry, and every field but the prefix is required.
	for name, body := range map[string]string{
		"a value":        `{"slot":"model","header":"x-api-key","placeholder":"avx_ph_model_0123456789abcdef","secret":"` + marker + `"}`,
		"no header":      `{"slot":"model","placeholder":"avx_ph_model_0123456789abcdef"}`,
		"no placeholder": `{"slot":"model","header":"x-api-key"}`,
	} {
		_, err := DecodeControl(frameOf("injector-config", `{"credentials":[],"allowPrivate":[],"blockRanges":0,"given":[`+body+`]}`))
		if err == nil || strings.Contains(err.Error(), marker) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestTheHostsOfACredential(t *testing.T) {
	base := Credential{Slot: "github", Kind: CredentialAuthorization, Placeholder: "avx_ph_github_0123456789abcdef",
		Secret: NewSecret([]byte("s3cret")), Hosts: []string{"github.com", "api.github.com"}}
	if err := (InjectorConfig{Credentials: []Credential{base}}).Validate(); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*Credential){
		"no host":    func(c *Credential) { c.Hosts = nil },
		"a wildcard": func(c *Credential) { c.Hosts = []string{"*.github.com"} },
		"a header":   func(c *Credential) { c.Header = "authorization" },
		"upper case": func(c *Credential) { c.Hosts = []string{"GitHub.com"} },
		"too many":   func(c *Credential) { c.Hosts = make([]string, MaxCredentialHosts+1) },
	} {
		c := base
		change(&c)
		if (InjectorConfig{Credentials: []Credential{c}}).Validate() == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestKeyQuestionAndAnswer(t *testing.T) {
	good := KeyQuestion{Ts: 1, ID: 1, Slot: "github", Host: "api.github.com", Method: "GET", Path: "/user"}
	if err := good.Validate(); err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*KeyQuestion){
		"no id": func(q *KeyQuestion) { q.ID = 0 }, "no time": func(q *KeyQuestion) { q.Ts = 0 },
		"no path": func(q *KeyQuestion) { q.Path = "" }, "a line end": func(q *KeyQuestion) { q.Path = "/a\nb" },
		"a long path": func(q *KeyQuestion) { q.Path = "/" + strings.Repeat("a", MaxKeyQuestionPath) },
		"a bad slot":  func(q *KeyQuestion) { q.Slot = "A b" },
	} {
		q := good
		change(&q)
		if q.Validate() == nil {
			t.Errorf("%s was taken", name)
		}
	}
	for _, a := range []string{KeyOnce, KeyRun, KeyRefuse} {
		if err := (KeyAnswer{ID: 1, Answer: a}).Validate(); err != nil {
			t.Error(err)
		}
	}
	if (KeyAnswer{ID: 1, Answer: "always"}).Validate() == nil || (KeyAnswer{Answer: KeyOnce}).Validate() == nil {
		t.Error("a bad answer was taken")
	}
	c := Credential{Slot: "github", Kind: CredentialAuthorization, Placeholder: "avx_ph_0123456789abcdef0123",
		Secret: NewSecret([]byte("s")), Hosts: []string{"a.example"}, AskHosts: []string{"b.example"}}
	if c.validate("c") == nil {
		t.Error("a question for a host that the key does not have was taken")
	}
}
