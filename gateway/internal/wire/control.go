package wire

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"net/netip"
	"strconv"
	"strings"

	"gitlab.com/koushamad/aviary/gateway/internal/netcheck"
)

// Network modes (spec 10.3, run.network.mode).
const (
	ModeAllowlist = "allowlist"
	ModeOpen      = "open"
)

// Rule is one network rule (spec 10.4, schemas/rule.schema.json). aviaryd
// fills every default before it sends a rule, so maxRequestBytes is always
// present.
type Rule struct {
	ID       string `json:"id"`
	Name     string `json:"name,omitempty"`
	Protocol string `json:"protocol"`
	Host     string `json:"host"`
	// Port 0 means the rule does not name a port.
	Port            int      `json:"port,omitempty"`
	Methods         []string `json:"methods,omitempty"`
	Paths           []string `json:"paths,omitempty"`
	Credential      string   `json:"credential,omitempty"`
	MaxRequestBytes int64    `json:"maxRequestBytes"`
	WebSocket       bool     `json:"websocket,omitempty"`
	Schema          string   `json:"schema,omitempty"`
}

// Validate checks the rule.
func (r Rule) Validate() error { return r.validate("rule") }

func (r Rule) validate(f string) error {
	if err := checkIdentifier(f+".id", r.ID, true); err != nil {
		return err
	}
	if err := checkText(f+".name", r.Name, MaxRuleNameBytes, false); err != nil {
		return err
	}
	// Spec is silent on tcp rules in v1: ADR 0006 defers them and the
	// version gate refuses the key, so the wire refuses them too.
	if err := oneOf(f+".protocol", r.Protocol, "http"); err != nil {
		return err
	}
	if err := checkHostPattern(f+".host", r.Host); err != nil {
		return err
	}
	if err := checkPort(f+".port", r.Port, false); err != nil {
		return err
	}
	if err := checkList(f+".methods", len(r.Methods), MaxMethods); err != nil {
		return err
	}
	for i, m := range r.Methods {
		if err := checkPattern(f+".methods["+strconv.Itoa(i)+"]", m, MaxMethodBytes, methodRE, true); err != nil {
			return err
		}
	}
	if err := checkList(f+".paths", len(r.Paths), MaxPaths); err != nil {
		return err
	}
	for i, p := range r.Paths {
		if err := checkPattern(f+".paths["+strconv.Itoa(i)+"]", p, MaxPathBytes, pathPatternRE, true); err != nil {
			return err
		}
	}
	if err := checkIdentifier(f+".credential", r.Credential, false); err != nil {
		return err
	}
	if r.MaxRequestBytes < 0 || r.MaxRequestBytes > MaxSafeInteger {
		return invalid(f+".maxRequestBytes", "not from 0 to 2^53 - 1")
	}
	return checkIdentifier(f+".schema", r.Schema, false)
}

// Policy is what av-proxy and av-injector decide with (spec 10.4).
type Policy struct {
	Rules []Rule `json:"rules"`
	// Deny is run.network.deny, the always-blocked hosts.
	Deny []string `json:"deny"`
	// AllowPrivate is run.network.allowPrivate, CIDR ranges.
	AllowPrivate []string `json:"allowPrivate"`
}

func (p Policy) validate(f string) error {
	if err := checkList(f+".rules", len(p.Rules), MaxRules); err != nil {
		return err
	}
	seen := make(map[string]bool, len(p.Rules))
	for i, r := range p.Rules {
		if err := r.validate(f + ".rules[" + strconv.Itoa(i) + "]"); err != nil {
			return err
		}
		if seen[r.ID] {
			return invalid(f+".rules["+strconv.Itoa(i)+"].id", "duplicate rule id")
		}
		seen[r.ID] = true
	}
	if err := checkList(f+".deny", len(p.Deny), MaxDenyEntries); err != nil {
		return err
	}
	for i, h := range p.Deny {
		if err := checkHostPattern(f+".deny["+strconv.Itoa(i)+"]", h); err != nil {
			return err
		}
	}
	return checkRanges(f+".allowPrivate", p.AllowPrivate)
}

func checkRanges(f string, ranges []string) error {
	if err := checkList(f, len(ranges), MaxRanges); err != nil {
		return err
	}
	for i, c := range ranges {
		if err := checkCIDR(f+"["+strconv.Itoa(i)+"]", c); err != nil {
			return err
		}
		// netcheck refuses every address when one entry lies outside the
		// ranges allowPrivate may open, so the wire refuses it here (review
		// A-6). 100.64.0.0/10 is not one of them.
		p, perr := netip.ParsePrefix(c)
		if perr != nil || netcheck.ValidateAllowPrivate([]netip.Prefix{p}) != nil {
			return invalid(f+"["+strconv.Itoa(i)+"]", "not inside a range allowPrivate may open")
		}
	}
	return nil
}

// Start is the first control message of av-netstack, and the second of
// av-proxy after its CA key.
type Start struct {
	Mode string `json:"mode"`
	// Names are the host names and patterns av-netstack answers for.
	Names  []string `json:"names"`
	Policy Policy   `json:"policy"`
}

// Type returns TypeStart.
func (Start) Type() Type { return TypeStart }

// Validate checks the message.
func (m Start) Validate() error {
	if err := oneOf("mode", m.Mode, ModeAllowlist, ModeOpen); err != nil {
		return err
	}
	if err := checkList("names", len(m.Names), MaxNames); err != nil {
		return err
	}
	for i, n := range m.Names {
		if err := checkHostPattern("names["+strconv.Itoa(i)+"]", n); err != nil {
			return err
		}
	}
	return m.Policy.validate("policy")
}

// wireBody sends empty lists as [] because the decoder refuses null.
func (m Start) wireBody() any {
	m.Names = nonNil(m.Names)
	m.Policy.Rules = nonNil(m.Policy.Rules)
	m.Policy.Deny = nonNil(m.Policy.Deny)
	m.Policy.AllowPrivate = nonNil(m.Policy.AllowPrivate)
	return m
}

func nonNil[T any](s []T) []T {
	if s == nil {
		return []T{}
	}
	return s
}

// AllowRule pushes one rule the person allowed during the run.
type AllowRule struct {
	Rule Rule `json:"rule"`
}

// Type returns TypeAllowRule.
func (AllowRule) Type() Type { return TypeAllowRule }

// Validate checks the message.
func (m AllowRule) Validate() error { return m.Rule.validate("rule") }

func (m AllowRule) wireBody() any { return m }

// Stop asks a helper to finish. Reason is for its log.
type Stop struct {
	Reason string `json:"reason,omitempty"`
}

// Type returns TypeStop.
func (Stop) Type() Type { return TypeStop }

// Validate checks the message.
func (m Stop) Validate() error { return checkText("reason", m.Reason, MaxReasonBytes, false) }

func (m Stop) wireBody() any { return m }

// CAKey carries the run CA to av-proxy (ruling G12, spec 10.6). Key is the
// PKCS#8 DER form of an ECDSA P-256 private key. aviaryd wipes it after the
// send; av-proxy keeps it in memory only.
type CAKey struct {
	// Certificate is the CA certificate in PEM form.
	Certificate string
	Key         Secret
}

type caKeyWire struct {
	Certificate string `json:"certificate"`
	Key         string `json:"key"`
}

// Type returns TypeCAKey.
func (CAKey) Type() Type { return TypeCAKey }

// Validate checks that the certificate is one CA certificate for a P-256
// key and that the key is a P-256 key matching it.
func (m CAKey) Validate() error {
	if m.Certificate == "" {
		return invalid("certificate", "empty")
	}
	if len(m.Certificate) > MaxCertificateBytes {
		return invalid("certificate", "longer than %d bytes", MaxCertificateBytes)
	}
	block, rest := pem.Decode([]byte(m.Certificate))
	if block == nil || block.Type != "CERTIFICATE" || len(strings.TrimSpace(string(rest))) != 0 {
		return invalid("certificate", "not exactly one PEM certificate")
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil || !cert.IsCA {
		return invalid("certificate", "not a CA certificate")
	}
	certKey, ok := cert.PublicKey.(*ecdsa.PublicKey)
	if !ok || certKey.Curve != elliptic.P256() {
		return invalid("certificate", "not for an ECDSA P-256 key")
	}
	if m.Key.Len() == 0 {
		return invalid("key", "empty")
	}
	if m.Key.Len() > MaxCAKeyBytes {
		return invalid("key", "longer than %d bytes", MaxCAKeyBytes)
	}
	parsed, err := x509.ParsePKCS8PrivateKey(m.Key.Reveal())
	if err != nil {
		return invalid("key", "not a PKCS#8 private key")
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return invalid("key", "not an ECDSA P-256 key")
	}
	if !key.PublicKey.Equal(certKey) {
		return invalid("key", "does not match the certificate")
	}
	return nil
}

func (m CAKey) wireBody() any {
	return caKeyWire{Certificate: m.Certificate, Key: base64.StdEncoding.EncodeToString(m.Key.Reveal())}
}

func decodeCAKey(body []byte) (Message, error) {
	var w caKeyWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	if len(w.Key) > base64.StdEncoding.EncodedLen(MaxCAKeyBytes) {
		return nil, invalid("key", "longer than %d bytes", MaxCAKeyBytes)
	}
	// Strict base64 still skips CR and LF; the wire form has neither.
	raw, err := base64.StdEncoding.Strict().DecodeString(w.Key)
	if err != nil || strings.ContainsAny(w.Key, "\r\n") {
		wipe(raw)
		return nil, invalid("key", "not standard base64")
	}
	m := CAKey{Certificate: w.Certificate, Key: Secret{b: raw}}
	if err := m.Validate(); err != nil {
		m.Key.Wipe()
		return nil, err
	}
	return m, nil
}

// Credential kinds (spec 10.7).
const (
	// CredentialHeader puts the secret in a header, after Prefix.
	CredentialHeader = "header"
	// CredentialBasic is the password of HTTP basic auth (amendment B3).
	CredentialBasic = "basic"
)

// Credential is one slot of the run, with its secret and its placeholder.
type Credential struct {
	Slot string
	Kind string
	// Header is the header the placeholder arrives in and the secret goes
	// into, lower case, for kind header.
	Header string
	// Prefix comes before the value in the header, such as "Bearer ".
	Prefix string
	// Placeholder is what the VM holds instead of the secret.
	Placeholder string
	Secret      Secret
}

type credentialWire struct {
	Slot        string `json:"slot"`
	Kind        string `json:"kind"`
	Header      string `json:"header,omitempty"`
	Prefix      string `json:"prefix,omitempty"`
	Placeholder string `json:"placeholder"`
	Secret      string `json:"secret"`
}

func (c Credential) validate(f string) error {
	if err := checkIdentifier(f+".slot", c.Slot, true); err != nil {
		return err
	}
	if err := oneOf(f+".kind", c.Kind, CredentialHeader, CredentialBasic); err != nil {
		return err
	}
	switch c.Kind {
	case CredentialHeader:
		if err := checkPattern(f+".header", c.Header, MaxHeaderNameBytes, headerNameRE, true); err != nil {
			return err
		}
		if len(c.Prefix) > MaxPrefixBytes {
			return invalid(f+".prefix", "longer than %d bytes", MaxPrefixBytes)
		}
		if !asciiPrintable(c.Prefix) {
			return invalid(f+".prefix", "a byte outside printable ASCII")
		}
	case CredentialBasic:
		if c.Header != "" || c.Prefix != "" {
			return invalid(f, "basic credential with a header or prefix")
		}
	}
	if err := checkText(f+".placeholder", c.Placeholder, MaxPlaceholderBytes, true); err != nil {
		return err
	}
	if len(c.Placeholder) < MinPlaceholderBytes || strings.ContainsAny(c.Placeholder, " :") {
		return invalid(f+".placeholder", "shorter than %d bytes, or holds a space or colon", MinPlaceholderBytes)
	}
	if c.Secret.Len() == 0 {
		return invalid(f+".secret", "empty")
	}
	if c.Secret.Len() > MaxCredentialBytes {
		return invalid(f+".secret", "longer than %d bytes", MaxCredentialBytes)
	}
	// A secret goes into a header: a control character there would split
	// the request. A colon would split a basic auth pair only in the user
	// part, so it is allowed in the password.
	if !asciiPrintable(string(c.Secret.Reveal())) {
		return invalid(f+".secret", "a byte outside printable ASCII")
	}
	if c.Secret.Len() > 0 && string(c.Secret.Reveal()) == c.Placeholder {
		return invalid(f+".secret", "equals the placeholder")
	}
	return nil
}

// InjectorConfig is the first control message of av-injector.
type InjectorConfig struct {
	Credentials []Credential
	// AllowPrivate is run.network.allowPrivate, CIDR ranges.
	AllowPrivate []string
}

type injectorConfigWire struct {
	Credentials  []credentialWire `json:"credentials"`
	AllowPrivate []string         `json:"allowPrivate"`
}

// Type returns TypeInjectorConfig.
func (InjectorConfig) Type() Type { return TypeInjectorConfig }

// Validate checks the message.
func (m InjectorConfig) Validate() error {
	if err := checkList("credentials", len(m.Credentials), MaxCredentials); err != nil {
		return err
	}
	slots := map[string]bool{}
	placeholders := map[string]bool{}
	for i, c := range m.Credentials {
		f := "credentials[" + strconv.Itoa(i) + "]"
		if err := c.validate(f); err != nil {
			return err
		}
		if slots[c.Slot] {
			return invalid(f+".slot", "duplicate slot")
		}
		if placeholders[c.Placeholder] {
			return invalid(f+".placeholder", "duplicate placeholder")
		}
		slots[c.Slot], placeholders[c.Placeholder] = true, true
	}
	return checkRanges("allowPrivate", m.AllowPrivate)
}

// Wipe overwrites every secret of the message.
func (m InjectorConfig) Wipe() {
	for _, c := range m.Credentials {
		c.Secret.Wipe()
	}
}

func (m InjectorConfig) wireBody() any {
	w := injectorConfigWire{Credentials: make([]credentialWire, len(m.Credentials)), AllowPrivate: nonNil(m.AllowPrivate)}
	for i, c := range m.Credentials {
		w.Credentials[i] = credentialWire{
			Slot: c.Slot, Kind: c.Kind, Header: c.Header, Prefix: c.Prefix,
			Placeholder: c.Placeholder, Secret: string(c.Secret.Reveal()),
		}
	}
	return w
}

func decodeInjectorConfig(body []byte) (Message, error) {
	var w injectorConfigWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := InjectorConfig{Credentials: make([]Credential, len(w.Credentials)), AllowPrivate: w.AllowPrivate}
	for i, c := range w.Credentials {
		m.Credentials[i] = Credential{
			Slot: c.Slot, Kind: c.Kind, Header: c.Header, Prefix: c.Prefix,
			Placeholder: c.Placeholder, Secret: Secret{b: []byte(c.Secret)},
		}
	}
	if err := m.Validate(); err != nil {
		m.Wipe()
		return nil, err
	}
	return m, nil
}
