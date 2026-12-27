package link

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha512"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"math/big"
	"time"
)

// protocolName is offered in the TLS handshake. A change of the wire gets a new number.
const protocolName = "aviary-link/1"

// Pin is the SHA-384 of a certificate's public key (its SubjectPublicKeyInfo). Whoever makes the keys of a
// run gives each end the pin of the other, over a way that is trusted already. It is no secret.
type Pin [sha512.Size384]byte

// PinOf gives the pin of a certificate.
func PinOf(cert *x509.Certificate) Pin { return sha512.Sum384(cert.RawSubjectPublicKeyInfo) }

// NewIdentity makes the key of one end for one run, in a certificate that it signs itself. The
// certificate names nobody, since only the pin counts.
func NewIdentity() (tls.Certificate, Pin, error) {
	key, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, Pin{}, err
	}
	// The dates are fixed, so that they tell nothing. checkPeer does not read them.
	form := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		NotBefore:    time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC),
		NotAfter:     time.Date(9999, 12, 31, 23, 59, 59, 0, time.UTC),
	}
	der, err := x509.CreateCertificate(rand.Reader, form, form, key.Public(), key)
	if err != nil {
		return tls.Certificate{}, Pin{}, err
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return tls.Certificate{}, Pin{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}, PinOf(leaf), nil
}

// ErrPeerKey says that the other end of a connection did not prove the key it should have.
var ErrPeerKey = errors.New("link: the peer does not have the key of this run")

// tlsConfig is the one set-up of TLS that a link knows. It serves both ends.
func tlsConfig(own tls.Certificate, peer Pin) *tls.Config {
	return &tls.Config{
		Certificates:           []tls.Certificate{own},
		MinVersion:             tls.VersionTLS13,
		MaxVersion:             tls.VersionTLS13,
		CurvePreferences:       []tls.CurveID{tls.SecP384r1MLKEM1024},
		NextProtos:             []string{protocolName},
		SessionTicketsDisabled: true,
		ClientAuth:             tls.RequireAnyClientCert,
		// The check by name and authority is off because the check by key in checkPeer replaces it.
		// TLS still proves that the peer holds the private key of the certificate it shows.
		InsecureSkipVerify: true,
		VerifyConnection:   func(s tls.ConnectionState) error { return checkPeer(s, peer) },
	}
}

func checkPeer(s tls.ConnectionState, want Pin) error {
	if s.Version != tls.VersionTLS13 || s.CurveID != tls.SecP384r1MLKEM1024 || s.DidResume {
		return errors.New("link: the peer agreed on a TLS set-up that is not allowed")
	}
	if s.NegotiatedProtocol != protocolName {
		return errors.New("link: the peer does not speak " + protocolName)
	}
	if len(s.PeerCertificates) != 1 {
		return ErrPeerKey
	}
	if got := PinOf(s.PeerCertificates[0]); subtle.ConstantTimeCompare(got[:], want[:]) != 1 {
		return ErrPeerKey
	}
	return nil
}
