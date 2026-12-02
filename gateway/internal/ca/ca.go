// Package ca makes and loads the run CA (spec 10.6, plan rulings G6, G12).
//
// aviaryd makes the CA for one run. The certificate goes to the guest; the key goes to av-proxy in
// the first control frame and is never written to disk or logged. The key types of this package
// never print their value: fmt, slog and errors show a fixed redaction text instead.
package ca

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net"
	"time"
)

// Validity is how long a run CA is valid (spec 10.6: 7 days).
const Validity = 7 * 24 * time.Hour

// ClockSkew moves NotBefore into the past so a guest clock a little behind the Mac still accepts
// the CA. Spec is silent: starting value (G17).
const ClockSkew = 5 * time.Minute

// CommonNamePrefix is the start of the CA common name; the run id follows (G6).
const CommonNamePrefix = "Aviary Run "

// MaxRunIDLength keeps the common name within the X.520 limit of 64 characters.
const MaxRunIDLength = 64 - len(CommonNamePrefix)

// MaxEncodedKeyLength bounds the encoded key a frame may carry. A P-256 PKCS#8 key is about 138
// bytes; base64 makes it about 184.
const MaxEncodedKeyLength = 512

// MaxCertificatePEMLength bounds the certificate text Load accepts. The guest limit is 16 KiB.
const MaxCertificatePEMLength = 16 * 1024

const redacted = "[redacted run CA key]"

// Errors. Their text never contains key material.
var (
	ErrRunID       = errors.New("ca: run id is empty, too long or has characters outside [A-Za-z0-9._-]")
	ErrKey         = errors.New("ca: key is not a valid ECDSA P-256 key")
	ErrCertificate = errors.New("ca: certificate is not a valid run CA certificate")
	ErrMismatch    = errors.New("ca: key does not belong to the certificate")
	ErrExpired     = errors.New("ca: certificate is not valid at this time")
	ErrDropped     = errors.New("ca: key was dropped")
)

// Key is the run CA private key. It never prints its value.
type Key struct {
	k *ecdsa.PrivateKey
}

// String returns a redaction text.
func (Key) String() string { return redacted }

// GoString returns a redaction text.
func (Key) GoString() string { return redacted }

// Format writes a redaction text for every verb.
func (Key) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, redacted) }

// LogValue keeps the key out of slog output.
func (Key) LogValue() slog.Value { return slog.StringValue(redacted) }

// MarshalJSON refuses, so a key is never put into JSON by mistake. Use EncodedKey for a frame.
func (Key) MarshalJSON() ([]byte, error) {
	return nil, errors.New("ca: a Key is not JSON; use EncodedKey")
}

// EncodedKey is the key as it travels in the control frame: base64 (standard, padded) of the
// PKCS#8 DER form. Spec is silent on the encoding; PKCS#8 in base64 is the plainest form for a
// JSON frame (G15). It prints as a redaction text; only MarshalJSON gives its value.
type EncodedKey string

// String returns a redaction text.
func (EncodedKey) String() string { return redacted }

// GoString returns a redaction text.
func (EncodedKey) GoString() string { return redacted }

// Format writes a redaction text for every verb.
func (EncodedKey) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, redacted) }

// LogValue keeps the key out of slog output.
func (EncodedKey) LogValue() slog.Value { return slog.StringValue(redacted) }

// MarshalJSON writes the value for the control frame.
func (e EncodedKey) MarshalJSON() ([]byte, error) { return json.Marshal(string(e)) }

// UnmarshalJSON reads the value from the control frame, with a size bound.
func (e *EncodedKey) UnmarshalJSON(b []byte) error {
	if len(b) > MaxEncodedKeyLength+2 {
		return ErrKey
	}
	var s string
	if err := json.Unmarshal(b, &s); err != nil {
		return ErrKey
	}
	*e = EncodedKey(s)
	return nil
}

// CA is a run CA: its certificate and, until dropped, its key.
type CA struct {
	cert *x509.Certificate
	key  Key
}

// String names the CA without its key.
func (c *CA) String() string {
	if c == nil || c.cert == nil {
		return "run CA <nil>"
	}
	return "run CA " + c.cert.Subject.CommonName
}

// GoString names the CA without its key.
func (c *CA) GoString() string { return c.String() }

// Format writes the CA name for every verb, never the key.
func (c *CA) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, c.String()) }

// LogValue keeps the key out of slog output.
func (c *CA) LogValue() slog.Value { return slog.StringValue(c.String()) }

// Certificate returns the parsed CA certificate.
func (c *CA) Certificate() *x509.Certificate { return c.cert }

// CertificatePEM returns the certificate as PEM text, the form ConfigureRun.caCertificate carries.
func (c *CA) CertificatePEM() []byte {
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.cert.Raw})
}

// Signer returns the private key for signing leaves. Only tlsmint calls it.
func (c *CA) Signer() (*ecdsa.PrivateKey, error) {
	if c.key.k == nil {
		return nil, ErrDropped
	}
	return c.key.k, nil
}

// EncodeKey returns the key in its frame form.
func (c *CA) EncodeKey() (EncodedKey, error) {
	if c.key.k == nil {
		return "", ErrDropped
	}
	der, err := x509.MarshalPKCS8PrivateKey(c.key.k)
	if err != nil {
		return "", ErrKey
	}
	return EncodedKey(base64.StdEncoding.EncodeToString(der)), nil
}

// Drop forgets the key. aviaryd calls it after the send (G12). Go cannot promise the memory is
// cleared; the key is no longer reachable from this value.
func (c *CA) Drop() { c.key = Key{} }

// New makes a run CA for runID, valid from now for Validity. random may be nil for crypto/rand.
func New(runID string, now time.Time, random io.Reader) (*CA, error) {
	if err := checkRunID(runID); err != nil {
		return nil, err
	}
	if random == nil {
		random = rand.Reader
	}
	k, err := ecdsa.GenerateKey(elliptic.P256(), random)
	if err != nil {
		return nil, fmt.Errorf("ca: generate key: %w", err)
	}
	serial, err := Serial(random)
	if err != nil {
		return nil, err
	}
	pub, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		return nil, ErrKey
	}
	ski := sha256.Sum256(pub)
	tmpl := &x509.Certificate{
		SerialNumber:          serial,
		Subject:               pkix.Name{CommonName: CommonNamePrefix + runID},
		NotBefore:             now.Add(-ClockSkew),
		NotAfter:              now.Add(Validity),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLen:            0,
		MaxPathLenZero:        true,
		SubjectKeyId:          ski[:20],
		// Spec is silent on name constraints. The CA must sign any host name in open mode, so DNS
		// names cannot be limited. Leaves never carry an address (tlsmint refuses IP literals), so
		// the CA excludes every IP range: a leaked key cannot sign for an address.
		ExcludedIPRanges: []*net.IPNet{
			{IP: net.IPv4zero.To4(), Mask: net.CIDRMask(0, 32)},
			{IP: net.IPv6zero, Mask: net.CIDRMask(0, 128)},
		},
	}
	der, err := x509.CreateCertificate(random, tmpl, tmpl, &k.PublicKey, k)
	if err != nil {
		return nil, fmt.Errorf("ca: create certificate: %w", err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, ErrCertificate
	}
	return &CA{cert: cert, key: Key{k: k}}, nil
}

// Load rebuilds a run CA in av-proxy from the certificate PEM and the frame key. It checks that
// the certificate is a run CA for runID, valid at now, and that the key belongs to it.
func Load(certPEM []byte, key EncodedKey, runID string, now time.Time) (*CA, error) {
	if err := checkRunID(runID); err != nil {
		return nil, err
	}
	if len(certPEM) == 0 || len(certPEM) > MaxCertificatePEMLength {
		return nil, ErrCertificate
	}
	block, rest := pem.Decode(certPEM)
	if block == nil || block.Type != "CERTIFICATE" || len(bytes.TrimSpace(rest)) != 0 {
		return nil, ErrCertificate
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return nil, ErrCertificate
	}
	if !cert.IsCA || !cert.BasicConstraintsValid || cert.MaxPathLen != 0 || !cert.MaxPathLenZero ||
		cert.KeyUsage&x509.KeyUsageCertSign == 0 || cert.Subject.CommonName != CommonNamePrefix+runID {
		return nil, ErrCertificate
	}
	if now.Before(cert.NotBefore) || now.After(cert.NotAfter) {
		return nil, ErrExpired
	}
	if err := cert.CheckSignatureFrom(cert); err != nil {
		return nil, ErrCertificate
	}
	k, err := decodeKey(key)
	if err != nil {
		return nil, err
	}
	pub, ok := cert.PublicKey.(*ecdsa.PublicKey)
	if !ok || !pub.Equal(&k.PublicKey) {
		return nil, ErrMismatch
	}
	return &CA{cert: cert, key: Key{k: k}}, nil
}

func decodeKey(e EncodedKey) (*ecdsa.PrivateKey, error) {
	if len(e) == 0 || len(e) > MaxEncodedKeyLength {
		return nil, ErrKey
	}
	der, err := base64.StdEncoding.Strict().DecodeString(string(e))
	if err != nil {
		return nil, ErrKey
	}
	parsed, err := x509.ParsePKCS8PrivateKey(der)
	if err != nil {
		return nil, ErrKey
	}
	k, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || k.Curve != elliptic.P256() {
		return nil, ErrKey
	}
	return k, nil
}

// Serial returns a random positive 128-bit certificate serial number.
func Serial(random io.Reader) (*big.Int, error) {
	if random == nil {
		random = rand.Reader
	}
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	for {
		n, err := rand.Int(random, limit)
		if err != nil {
			return nil, fmt.Errorf("ca: serial: %w", err)
		}
		if n.Sign() > 0 {
			return n, nil
		}
	}
}

// checkRunID accepts 1 to MaxRunIDLength bytes of [A-Za-z0-9._-]. Spec is silent on the run id
// alphabet here; this is the stricter reading, so the common name holds no control or non-ASCII
// bytes.
func checkRunID(id string) error {
	if id == "" || len(id) > MaxRunIDLength {
		return ErrRunID
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9', c == '.', c == '_', c == '-':
		default:
			return ErrRunID
		}
	}
	return nil
}
