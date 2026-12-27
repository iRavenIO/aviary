package proxy

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"regexp"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/ca"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
)

// InjectorHeader goes first on every stream av-proxy opens to av-injector,
// before the canonical request. It tells the injector which run, scheme,
// host, port, rule and credential slot the proxy decided the request under.
// The injector checks the request again itself; the header only
// names what to check against.
//
// Layout, all numbers big-endian:
//
//	magic "AVPI" | version 1 | body length, 2 bytes |
//	port, 2 bytes | run id | scheme | host | rule id | slot
//
// Each of the five texts is a one-byte length and that many bytes. The body
// length counts everything after itself. Decoding refuses any other
// length, any byte left over and any field outside its form.
type InjectorHeader struct {
	// RunID is the run the proxy serves.
	RunID string
	// Scheme is "http" or "https", or for a relayed stream SchemeBypass (the
	// bypass list) or SchemeSSH.
	Scheme string
	// Host is the canonical host of the request (policy.CanonicalHost). An
	// IPv6 address is written without brackets, as httpcanon writes it.
	Host string
	// Port is the destination port, 1 to 65535.
	Port int
	// RuleID is the id of the rule that allowed the request, or empty in
	// open mode when no rule matched.
	RuleID string
	// Slot is the credential slot the rule names, or empty.
	Slot string
}

// Injector header layout.
const (
	injectorMagic   = "AVPI"
	injectorVersion = 1
	// injectorPrefixBytes is the magic, the version and the body length.
	injectorPrefixBytes = len(injectorMagic) + 1 + 2
	// maxIdentifierBytes bounds a rule id or a slot name (the wire limit).
	maxIdentifierBytes = 64
	// MaxInjectorHeaderBytes is the longest header: the prefix, the port and
	// five length bytes, and the longest value of each text.
	MaxInjectorHeaderBytes = injectorPrefixBytes + 2 + 5 +
		ca.MaxRunIDLength + len("https") + policyMaxHostBytes + 2*maxIdentifierBytes
	policyMaxHostBytes = 253
)

// ErrInjectorHeader is returned for every header that is refused. The error
// text never quotes the header's bytes.
var ErrInjectorHeader = errors.New("proxy: injector header refused")

var (
	runIDRE      = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
	identifierRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]*$`)
)

func headerError(what string) error { return fmt.Errorf("%w: %s", ErrInjectorHeader, what) }

// Validate checks every field.
func (h InjectorHeader) Validate() error {
	if h.RunID == "" || len(h.RunID) > ca.MaxRunIDLength || !runIDRE.MatchString(h.RunID) {
		return headerError("run id")
	}
	if h.Scheme != "http" && h.Scheme != "https" && h.Scheme != SchemeBypass && h.Scheme != SchemeSSH {
		return headerError("scheme")
	}
	if h.Scheme == SchemeBypass || h.Scheme == SchemeSSH {
		// A relayed stream goes to a name, a bypass one on port
		// 443 and an SSH one on port 22, and carries no rule
		// and no credential slot: nothing is injected into it.
		port := BypassPort
		if h.Scheme == SchemeSSH {
			port = policy.SSHPort
		}
		if h.Port != port || h.RuleID != "" || h.Slot != "" {
			return headerError("relayed stream")
		}
		if a, err := netip.ParseAddr(h.Host); err == nil && a.IsValid() {
			return headerError("relayed stream to an address")
		}
	}
	if !canonicalRequestHost(h.Host) {
		return headerError("host")
	}
	if h.Port < 1 || h.Port > 65535 {
		return headerError("port")
	}
	if h.RuleID != "" && (len(h.RuleID) > maxIdentifierBytes || !identifierRE.MatchString(h.RuleID)) {
		return headerError("rule id")
	}
	if h.Slot != "" {
		if len(h.Slot) > maxIdentifierBytes || !identifierRE.MatchString(h.Slot) {
			return headerError("slot")
		}
		// A credential goes only with the rule that names it, over https.
		if h.RuleID == "" || h.Scheme != "https" {
			return headerError("slot without a rule or over http")
		}
	}
	return nil
}

// canonicalRequestHost reports whether s is a host in the exact form
// httpcanon gives: a canonical name, or an address in netip's form with no
// zone and no brackets.
func canonicalRequestHost(s string) bool {
	if s == "" || len(s) > policyMaxHostBytes {
		return false
	}
	if a, err := netip.ParseAddr(s); err == nil {
		return a.Zone() == "" && a.String() == s
	}
	c, addr, err := policy.CanonicalHost(s)
	return err == nil && !addr.IsValid() && c == s && !strings.Contains(s, "*")
}

// Marshal returns the header bytes.
func (h InjectorHeader) Marshal() ([]byte, error) {
	if err := h.Validate(); err != nil {
		return nil, err
	}
	body := make([]byte, 0, 2+5+len(h.RunID)+len(h.Scheme)+len(h.Host)+len(h.RuleID)+len(h.Slot))
	body = binary.BigEndian.AppendUint16(body, uint16(h.Port))
	for _, s := range []string{h.RunID, h.Scheme, h.Host, h.RuleID, h.Slot} {
		body = append(body, byte(len(s)))
		body = append(body, s...)
	}
	b := make([]byte, 0, injectorPrefixBytes+len(body))
	b = append(b, injectorMagic...)
	b = append(b, injectorVersion)
	b = binary.BigEndian.AppendUint16(b, uint16(len(body)))
	return append(b, body...), nil
}

// UnmarshalInjectorHeader parses exactly one header and refuses anything
// else.
func UnmarshalInjectorHeader(b []byte) (InjectorHeader, error) {
	if len(b) < injectorPrefixBytes || len(b) > MaxInjectorHeaderBytes {
		return InjectorHeader{}, headerError("length")
	}
	if !bytes.Equal(b[:len(injectorMagic)], []byte(injectorMagic)) {
		return InjectorHeader{}, headerError("magic")
	}
	if b[len(injectorMagic)] != injectorVersion {
		return InjectorHeader{}, headerError("version")
	}
	n := int(binary.BigEndian.Uint16(b[len(injectorMagic)+1:]))
	body := b[injectorPrefixBytes:]
	if n != len(body) || n < 2+5 {
		return InjectorHeader{}, headerError("body length")
	}
	h := InjectorHeader{Port: int(binary.BigEndian.Uint16(body))}
	p := body[2:]
	var texts [5]string
	for i := range texts {
		if len(p) < 1 || len(p) < 1+int(p[0]) {
			return InjectorHeader{}, headerError("text length")
		}
		l := int(p[0])
		texts[i] = string(p[1 : 1+l])
		p = p[1+l:]
	}
	if len(p) != 0 {
		return InjectorHeader{}, headerError("trailing bytes")
	}
	h.RunID, h.Scheme, h.Host, h.RuleID, h.Slot = texts[0], texts[1], texts[2], texts[3], texts[4]
	if err := h.Validate(); err != nil {
		return InjectorHeader{}, err
	}
	return h, nil
}

// ReadInjectorHeader reads exactly one header from r and nothing more, so
// the canonical request that follows stays in r.
func ReadInjectorHeader(r io.Reader) (InjectorHeader, error) {
	var prefix [injectorPrefixBytes]byte
	if _, err := io.ReadFull(r, prefix[:]); err != nil {
		return InjectorHeader{}, headerError("short read")
	}
	n := int(binary.BigEndian.Uint16(prefix[len(injectorMagic)+1:]))
	if injectorPrefixBytes+n > MaxInjectorHeaderBytes {
		return InjectorHeader{}, headerError("length")
	}
	b := make([]byte, injectorPrefixBytes+n)
	copy(b, prefix[:])
	if _, err := io.ReadFull(r, b[injectorPrefixBytes:]); err != nil {
		return InjectorHeader{}, headerError("short read")
	}
	return UnmarshalInjectorHeader(b)
}
