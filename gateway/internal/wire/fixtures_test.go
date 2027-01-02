package wire

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/pem"
	"math/big"
	"strings"
	"sync"
	"testing"
	"time"
)

// marker is the fake secret every test looks for. It is not a real
// credential.
const marker = "MARKERSECRET-4f1c9e2a7b"

type testCA struct {
	certPEM string
	keyDER  []byte
}

var (
	caOnce sync.Once
	caVal  testCA
)

func makeCA(t testing.TB, isCA bool, curve elliptic.Curve) testCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(curve, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Aviary Run test"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(7 * 24 * time.Hour),
		IsCA:                  isCA,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return testCA{
		certPEM: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
		keyDER:  keyDER,
	}
}

func fixtureCA(t testing.TB) testCA {
	caOnce.Do(func() { caVal = makeCA(t, true, elliptic.P256()) })
	return caVal
}

func sampleRule() Rule {
	return Rule{
		ID: "anthropic-messages", Name: "Claude API", Protocol: "http", Host: "api.anthropic.com",
		Port: 443, Methods: []string{"POST"}, Paths: []string{"/v1/messages", "/v1/*/count", "/v2/**"},
		Credential: "anthropic", MaxRequestBytes: 32 << 20, WebSocket: false, Schema: "anthropic-messages",
	}
}

func sampleCredential() Credential {
	return Credential{
		Slot: "anthropic", Kind: CredentialHeader, Header: "x-api-key",
		Placeholder: "avx_ph_anthropic_0123456789abcdef", Secret: NewSecret([]byte(marker)),
	}
}

// samples returns one valid message of every type.
func samples(t testing.TB) []Message {
	ca := fixtureCA(t)
	return []Message{
		Start{Mode: ModeAllowlist, Names: []string{"api.anthropic.com", "*.npmjs.org"}, Policy: Policy{
			Rules: []Rule{sampleRule()}, Deny: []string{"evil.example"}, AllowPrivate: []string{"10.1.0.0/16"},
			Bypass: []string{"*.bank.example", "pinned.example"},
		}},
		Start{Mode: ModeOpen},
		InjectorConfig{Credentials: []Credential{sampleCredential(), {
			Slot: "git", Kind: CredentialBasic, Placeholder: "avx_ph_git_fedcba9876543210", Secret: NewSecret([]byte(marker + ":x")),
		}}, AllowPrivate: []string{"192.168.5.0/24", "fd00::/8"}},
		AllowRule{Rule: Rule{ID: "extra", Protocol: "http", Host: "example.com", MaxRequestBytes: 1 << 20}},
		RemoveRule{ID: "extra"},
		SetRules{Number: 2, Mode: ModeAllowlist, Rules: []Rule{{ID: "docs", Protocol: "http", Host: "docs.example.com"}}, Deny: []string{"*.evil.example.com"}},
		RulesSet{Number: 2},
		LineConfig{Pin: base64.StdEncoding.EncodeToString(make([]byte, 48)), Channels: []string{"sign", "model"}},
		LineKey{Public: base64.StdEncoding.EncodeToString(make([]byte, 96))},
		LineState{Up: true},
		MakeSealingKey{},
		SealedSecret{For: `{"name":"token"}`, Enc: base64.StdEncoding.EncodeToString(make([]byte, SealingKeyBytes)), Ciphertext: base64.StdEncoding.EncodeToString(make([]byte, sealTagBytes+1))},
		KeyAnswer{ID: 1, Answer: KeyRun},
		SetMode{Mode: ModeAllowlist, AgentRules: []Rule{sampleRule()}},
		SetMode{Mode: ModeOpen},
		SetCredential{Slot: "anthropic", Secret: NewSecret([]byte(marker))},
		Stop{},
		Stop{Reason: "run ended"},
		BlockRanges{Part: 1, Parts: 1, Total: 2, Ranges: []BlockRange{
			{From: "1.2.3.0", To: "1.2.3.255", Reason: BlockReasonAddress},
			{From: "2400:fd00::", To: "2400:fd00:ffff:ffff:ffff:ffff:ffff:ffff", Reason: BlockReasonCountry, Country: "KP"},
		}},
		Connection{ID: 1, StartTs: 1764633600000000, EndTs: 1764633601000000, Protocol: "https",
			Visibility: VisibilityInspected, Name: "api.anthropic.com", Address: "198.18.0.5", Port: 443,
			SNI: "api.anthropic.com", ALPN: "h2", BytesUp: 10, BytesDown: 20, PacketsUp: 1, PacketsDown: 2,
			Status: StatusCompleted, RuleID: "anthropic-messages"},
		Exchange{ID: 1, ConnectionID: 1, Ts: 1764633600000000, Method: "POST", Host: "api.anthropic.com",
			Path: "/v1/messages?beta=true", Status: 200, BytesUp: 100, BytesDown: 200, DurationMs: 5,
			RuleID: "anthropic-messages", Decision: DecisionAllowed},
		Exchange{ID: 2, ConnectionID: 1, Ts: 1764633600000000, Method: "GET", Host: "10.0.0.1",
			Path: "/", Decision: DecisionBlocked, Reason: "address not allowed"},
		SSHStream{ID: 1, Name: "git.example.com", Open: true},
		SSHSession{ID: 1, Name: "git.example.com", HostKey: []byte("k"), Signature: []byte("s")},
		DropCounters{Counters: []DropCounter{{Kind: "ipv6", Packets: 3, FirstTs: 1, LastTs: 2}}},
		DropCounters{},
		CloneLoginGone{},
		SealingKey{Public: base64.StdEncoding.EncodeToString(make([]byte, SealingKeyBytes))},
		SecretOpened{Slot: "token", Opened: true},
		ModelCallLimit{Limit: 3}, ModelGatewayCeiling{Of: "run"},
		CloneLoginGone{Refused: "the id is in use"},
		KeyQuestion{Ts: 1764633600000000, ID: 1, Slot: "github", Host: "api.github.com", Method: "GET", Path: "/user"},
		KeyUse{Ts: 1764633600000000, Slot: "github", Host: "api.github.com"},
		Alert{Ts: 1764633600000000, Kind: AlertPlaceholderMisuse, Host: "evil.example", Slot: "anthropic",
			ConnectionID: 1, ExchangeID: 2, Detail: "placeholder sent to a host outside its rule"},
		CACertificate{Certificate: ca.certPEM},
		Exchange{ID: 3, ConnectionID: 1, Ts: 1764633600000000, Method: "POST", Host: "api.anthropic.com",
			Path: "/v1/messages", Status: 200, Decision: DecisionAllowed, CaptureKey: 7},
		Event{Ts: 1764633600000000, Kind: EventKindTool, Origin: EventOriginResponse, Status: EventStatusRunning,
			ToolUseID: "toolu_01A", Summary: "Bash ls -la", Text: "{\"command\":\"ls -la\"}\nline two",
			Attrs: Attrs{Strings: map[string]string{"phase": "call", "tool": "Bash"}, Ints: map[string]int64{"turn": 2}}},
		Event{Ts: 1, Kind: EventKindContext, Origin: EventOriginResponse, Status: EventStatusOK, Summary: "caf\u00e9 \u2603"},
		Capture{Version: CaptureVersion, Exchange: 7, Part: CapturePartRequestBody, Seq: 0, Data: []byte("{\"a\":1}\x00\xff"), Last: false},
		Capture{Version: CaptureVersion, Exchange: 7, Part: CapturePartResponseBody, Seq: 1 << 40, Last: true, Cut: true,
			Size: 1 << 50, SHA384: "38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da274edebfe76f65fbd51ad2f14898b95b"},
		SetBrowserSecret{Scope: "run-1", Site: "example.com", Fake: "abcDEF12--", Secret: NewSecret([]byte("xyzQRS98!@"))},
		BrowserCookies{Scope: "project-0123456789abcdef", Run: true, Items: []BrowserCookie{
			{Site: "example.com", Host: "www.example.com", Name: "sid", Placeholder: "avs_" + strings.Repeat("a1B2", 8), Value: NewSecret([]byte(marker)), Attrs: "Path=/; Secure"},
			{Site: "example.com", Host: "example.com", Name: "old", Placeholder: "avs_" + strings.Repeat("Z9y8", 8)},
		}},
		BrowserCookies{Scope: "all"},
		ClearBrowserScope{Scope: "project-0123456789abcdef", Sites: []string{"example.com", "www.example.org"}},
		ClearBrowserScope{Scope: "all", Sites: []string{}},
		BrowserCookieSeen{Scope: "all", BrowserCookie: BrowserCookie{Site: "example.com", Host: "a.example.com", Name: "sid",
			Placeholder: "avs_" + strings.Repeat("a1B2", 8), Value: NewSecret([]byte(marker)), Attrs: "Domain=.example.com"}},
	}
}

// frameOf wraps a body in an envelope by hand, for negative tests.
func frameOf(typ, body string) []byte {
	return []byte(`{"version":1,"type":"` + typ + `","body":` + body + `}`)
}
