package wire

import (
	"fmt"
	"net/netip"
	"runtime"
	"strings"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
)

// A-3: a record host may not carry an IPv6 zone, which may hold any byte, and
// an address must be in canonical form.
func TestRecordHostRefusesZoneAndNonCanonical(t *testing.T) {
	bad := []string{
		"fe80::1%\n2026-12-02 FAKE LOG LINE \u001b[31m",
		"::1%\r\nX",
		"fe80::1%en0",
		"FE80::1",
		"0:0:0:0:0:0:0:1",
	}
	for _, h := range bad {
		ms := map[string]Message{
			"exchange.host":   Exchange{ID: 1, ConnectionID: 1, Ts: 1, Method: "GET", Host: h, Path: "/", Decision: DecisionAllowed},
			"alert.host":      Alert{Ts: 1, Kind: AlertForeignCredential, Host: h, Detail: "x"},
			"connection.name": Connection{ID: 1, StartTs: 1, Protocol: "https", Visibility: VisibilityInspected, Status: StatusCompleted, Name: h},
			"connection.sni":  Connection{ID: 1, StartTs: 1, Protocol: "https", Visibility: VisibilityInspected, Status: StatusCompleted, SNI: h},
		}
		for field, m := range ms {
			if _, err := Encode(m); err == nil {
				t.Errorf("%s %q: Encode accepted it", field, h)
			}
		}
	}
	// The failing cases of the review, as frames built by hand.
	frames := map[string][]byte{
		"exchange": frameOf("exchange", strings.Replace(goodExchange, `"host":"a.example"`, `"host":"fe80::1%\n2026-12-02 FAKE LOG LINE \u001b[31m"`, 1)),
		"alert":    frameOf("alert", `{"ts":1,"kind":"foreign-credential","host":"::1%\r\nX","detail":"x"}`),
	}
	for name, f := range frames {
		if m, err := DecodeRecord(f); err == nil {
			t.Errorf("%s: DecodeRecord accepted %#v", name, m)
		}
	}
	// Canonical addresses still pass.
	for _, h := range []string{"::1", "fe80::1", "10.0.0.1"} {
		e := Exchange{ID: 1, ConnectionID: 1, Ts: 1, Method: "GET", Host: h, Path: "/", Decision: DecisionAllowed}
		if _, err := Encode(e); err != nil {
			t.Errorf("%q refused: %v", h, err)
		}
	}
}

// A-6: allowPrivate on the wire accepts exactly what netcheck accepts.
func TestAllowPrivateAgreesWithNetcheck(t *testing.T) {
	cases := map[string]bool{
		"10.0.0.0/8":          true,
		"10.1.0.0/16":         true,
		"172.16.0.0/12":       true,
		"172.20.1.0/24":       true,
		"192.168.0.0/16":      true,
		"fd00::/8":            true,
		"fc00::/7":            true,
		"0.0.0.0/0":           false,
		"::/0":                false,
		"8.0.0.0/7":           false,
		"100.64.0.0/10":       false,
		"100.64.1.0/24":       false,
		"127.0.0.0/8":         false,
		"169.254.0.0/16":      false,
		"172.0.0.0/8":         false,
		"10.0.0.0/7":          false,
		"8.8.8.0/24":          false,
		"::ffff:10.0.0.0/104": false,
		"fe80::/10":           false,
	}
	for c, want := range cases {
		p := netip.MustParsePrefix(c)
		if got := netcheck.ValidateAllowPrivate([]netip.Prefix{p}) == nil; got != want {
			t.Fatalf("%s: netcheck says %v, table says %v", c, got, want)
		}
		for _, m := range []Message{
			Start{Mode: ModeOpen, Policy: Policy{AllowPrivate: []string{c}}},
			InjectorConfig{AllowPrivate: []string{"10.0.0.0/8", c}},
		} {
			_, err := Encode(m)
			if (err == nil) != want {
				t.Errorf("%s in %s: wire accepts %v, netcheck %v (%v)", c, m.Type(), err == nil, want, err)
			}
		}
	}
	if _, err := DecodeControl(frameOf("injector-config", `{"credentials":[],"allowPrivate":["100.64.0.0/10"],"blockRanges":0}`)); err == nil {
		t.Error("DecodeControl accepted 100.64.0.0/10")
	}
}

// A-7: an unknown field stops the strict decoder at once, so a 1 MiB frame
// with one costs little memory: no more than a few times the frame, for the
// decoder's buffer and the body's bytes. Before the fix it took about 100 MiB.
func TestStrictDecoderUnknownFieldAllocatesLittle(t *testing.T) {
	head := `{"version":1,"type":"exchange","body":{"x":[`
	tail := `]}}`
	n := (MaxFrameBytes - len(head) - len(tail)) / 2
	frame := []byte(head + strings.TrimSuffix(strings.Repeat("0,", n), ",") + tail)
	if len(frame) > MaxFrameBytes || len(frame) < MaxFrameBytes-8 {
		t.Fatalf("frame is %d bytes", len(frame))
	}
	if _, err := DecodeRecord(frame); err == nil {
		t.Fatal("accepted an unknown field")
	}
	// The same with the unknown field in the envelope, after a large body.
	envFrame := []byte(`{"version":1,"type":"exchange","x":[` + strings.TrimSuffix(strings.Repeat("0,", n-40), ",") + `],"body":{}}`)
	for name, f := range map[string][]byte{"body": frame, "envelope": envFrame} {
		var before, after runtime.MemStats
		runtime.GC()
		runtime.ReadMemStats(&before)
		_, err := DecodeRecord(f)
		runtime.ReadMemStats(&after)
		if err == nil {
			t.Fatalf("%s: accepted an unknown field", name)
		}
		got := after.TotalAlloc - before.TotalAlloc
		t.Logf("%s: %d bytes allocated for a %d byte frame", name, got, len(f))
		if got > 4<<20 {
			t.Errorf("%s: %d bytes allocated, want at most 4 MiB", name, got)
		}
	}
}

// A-8: the wire host pattern accepts no name the policy's CanonicalHost
// refuses.
func TestHostPatternFollowsPolicy(t *testing.T) {
	bad := []string{
		"A.example", "a.EXAMPLE", "*.Example.com",
		"localhost", "x.localhost", "*.localhost",
		"a.1", "1.2.3.4.5", "example.123", "0x1f", "a.0x7f000001", "a.0x",
		"2130706433",
	}
	rule := func(h string) Message { r := sampleRule(); r.Host = h; return AllowRule{Rule: r} }
	for _, h := range bad {
		for _, m := range []Message{
			rule(h),
			Start{Mode: ModeOpen, Names: []string{h}},
			Start{Mode: ModeOpen, Policy: Policy{Deny: []string{h}}},
		} {
			if _, err := Encode(m); err == nil {
				t.Errorf("%q in %s accepted", h, m.Type())
			}
		}
		if strings.HasPrefix(h, "*.") {
			continue
		}
		e := Exchange{ID: 1, ConnectionID: 1, Ts: 1, Method: "GET", Host: h, Path: "/", Decision: DecisionAllowed}
		if _, err := Encode(e); err == nil {
			t.Errorf("exchange host %q accepted", h)
		}
	}
	good := []string{"a.example", "*.example.com", "a1.example", "x.0xg", "a.b2", "localhost1.example", "xn--bcher-kva.example"}
	for _, h := range good {
		if _, err := Encode(rule(h)); err != nil {
			t.Errorf("%q refused: %v", h, err)
		}
	}
}

// A-9: a secret and its prefix are printable ASCII only; the header name is
// lower case; the prefix is at most 32 bytes. No error quotes the secret.
func TestCredentialBytesMatchTheStore(t *testing.T) {
	cred := func(f func(*Credential)) Message {
		c := sampleCredential()
		f(&c)
		return InjectorConfig{Credentials: []Credential{c}}
	}
	cases := map[string]Message{
		"secret with U+00A0":  cred(func(c *Credential) { c.Secret = NewSecret([]byte(marker + "\u00a0")) }),
		"secret with U+FEFF":  cred(func(c *Credential) { c.Secret = NewSecret([]byte("\ufeff" + marker)) }),
		"secret with é":       cred(func(c *Credential) { c.Secret = NewSecret([]byte(marker + "é")) }),
		"secret with DEL":     cred(func(c *Credential) { c.Secret = NewSecret([]byte(marker + "\x7f")) }),
		"secret with tab":     cred(func(c *Credential) { c.Secret = NewSecret([]byte(marker + "\t")) }),
		"prefix with U+00A0":  cred(func(c *Credential) { c.Prefix = "Bearer\u00a0" }),
		"prefix too long":     cred(func(c *Credential) { c.Prefix = strings.Repeat("a", MaxPrefixBytes+1) }),
		"header upper case":   cred(func(c *Credential) { c.Header = "X-Api-Key" }),
		"basic secret U+FEFF": InjectorConfig{Credentials: []Credential{{Slot: "git", Kind: CredentialBasic, Placeholder: "avx_ph_git_fedcba9876543210", Secret: NewSecret([]byte(marker + ":\ufeff"))}}},
	}
	for name, m := range cases {
		_, err := Encode(m)
		if err == nil {
			t.Errorf("%s: Encode accepted it", name)
			continue
		}
		assertNoSecret(t, name, err.Error())
	}
	frame := frameOf("injector-config", `{"credentials":[{"slot":"a","kind":"header","header":"x-api-key","placeholder":"avx_ph_a_0123456789abcdef","secret":"`+marker+`\u00a0"}],"allowPrivate":[],"blockRanges":0}`)
	_, err := DecodeControl(frame)
	if err == nil {
		t.Fatal("DecodeControl accepted a non-ASCII secret")
	}
	assertNoSecret(t, "decode", err.Error())
	// Every printable ASCII byte, and a prefix of exactly 32 bytes, pass.
	var all strings.Builder
	for b := byte(0x20); b <= 0x7e; b++ {
		all.WriteByte(b)
	}
	ok := cred(func(c *Credential) {
		c.Secret = NewSecret([]byte(all.String()))
		c.Prefix = strings.Repeat("a", MaxPrefixBytes)
	})
	if _, err := Encode(ok); err != nil {
		t.Fatal(fmt.Sprint("printable ASCII refused: ", err))
	}
}
