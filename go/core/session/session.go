package session

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"math/big"
	"net/http"
	"time"
)

const (
	// protocol is what TLS offers. The version of what is spoken stands in the paths.
	protocol = "http/1.1"
	// pathProof is the first request on each connection.
	pathProof = "/proof"
	maxProof  = 32 << 10
)

// NewKey makes the key of one end, in a certificate that it signs itself. The certificate names nobody and does
// not expire: who may speak and until when is written elsewhere.
func NewKey() (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	form := &x509.Certificate{SerialNumber: big.NewInt(1), NotBefore: time.Unix(0, 0),
		NotAfter: time.Date(9999, 12, 31, 23, 59, 59, 0, time.UTC), KeyUsage: x509.KeyUsageDigitalSignature}
	der, err := x509.CreateCertificate(rand.Reader, form, form, key.Public(), key)
	if err != nil {
		return tls.Certificate{}, err
	}
	leaf, err := x509.ParseCertificate(der)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}, err
}

// PinOf stands for the key of a certificate: `sha384:` and the hex of the SHA-384 of its SubjectPublicKeyInfo.
func PinOf(cert *x509.Certificate) string { return PinOfKey(cert.RawSubjectPublicKeyInfo) }

// PinOfKey is [PinOf] for a SubjectPublicKeyInfo in DER.
func PinOfKey(der []byte) string {
	sum := sha512.Sum384(der)
	return "sha384:" + hex.EncodeToString(sum[:])
}

// Caller gives the pin of whoever sent a request, from its connection and from nowhere else.
func Caller(r *http.Request) (pin string, ok bool) {
	if r.TLS == nil || len(r.TLS.PeerCertificates) != 1 {
		return "", false
	}
	return PinOf(r.TLS.PeerCertificates[0]), true
}

var errKey = errors.New("session: the other end has no key of P-384, or shows more than one certificate")

// config is the one set-up of TLS here. check looks at the certificate of the other end, whose key it has proved.
func config(own tls.Certificate, check func(*x509.Certificate) error) *tls.Config {
	return &tls.Config{
		Certificates:           []tls.Certificate{own},
		MinVersion:             tls.VersionTLS13,
		MaxVersion:             tls.VersionTLS13,
		CurvePreferences:       []tls.CurveID{tls.SecP384r1MLKEM1024},
		NextProtos:             []string{protocol},
		SessionTicketsDisabled: true,
		ClientAuth:             tls.RequireAnyClientCert,
		// No name and no authority is looked at, in both directions: the key is what counts, and check knows it.
		InsecureSkipVerify: true,
		VerifyConnection: func(s tls.ConnectionState) error {
			if s.Version != tls.VersionTLS13 || s.CurveID != tls.SecP384r1MLKEM1024 || s.DidResume || s.NegotiatedProtocol != protocol {
				return errors.New("session: TLS agreed on something that is not allowed here")
			}
			if len(s.PeerCertificates) != 1 || publicOf(s.PeerCertificates[0]) == nil {
				return errKey
			}
			return check(s.PeerCertificates[0])
		},
	}
}

// publicOf gives X and Y of a key of P-384, or nil for another key.
func publicOf(cert *x509.Certificate) []byte {
	key, ok := cert.PublicKey.(*ecdsa.PublicKey)
	if !ok || key.Curve != elliptic.P384() {
		return nil
	}
	raw, err := key.Bytes()
	if err != nil {
		return nil
	}
	return raw[1:]
}
