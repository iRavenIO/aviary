package ca

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"log/slog"
	"math/big"
	"strings"
	"testing"
	"time"
)

const runID = "run_01JD7Q3V8W2X4Y6Z8A0B2C4D6E"

var t0 = time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)

func mustNew(t *testing.T) *CA {
	t.Helper()
	c, err := New(runID, t0, nil)
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return c
}

func TestNewCertificateShape(t *testing.T) {
	c := mustNew(t)
	cert := c.Certificate()
	if cert.Subject.CommonName != "Aviary Run "+runID {
		t.Errorf("common name %q", cert.Subject.CommonName)
	}
	if !cert.IsCA || !cert.BasicConstraintsValid || cert.MaxPathLen != 0 || !cert.MaxPathLenZero {
		t.Errorf("not a CA with path length 0: %+v", cert.BasicConstraintsValid)
	}
	if cert.KeyUsage != x509.KeyUsageCertSign|x509.KeyUsageCRLSign {
		t.Errorf("key usage %v", cert.KeyUsage)
	}
	pub, ok := cert.PublicKey.(*ecdsa.PublicKey)
	if !ok || pub.Curve != elliptic.P256() {
		t.Errorf("key is not P-256")
	}
	if got := cert.NotAfter.Sub(t0); got != Validity {
		t.Errorf("validity %v, want %v", got, Validity)
	}
	if !cert.NotBefore.Before(t0) {
		t.Errorf("NotBefore %v not before now", cert.NotBefore)
	}
	if len(cert.ExcludedIPRanges) != 2 {
		t.Errorf("excluded IP ranges %v", cert.ExcludedIPRanges)
	}
	if cert.SerialNumber.Sign() <= 0 {
		t.Errorf("serial %v", cert.SerialNumber)
	}
	if Validity != 7*24*time.Hour {
		t.Errorf("Validity %v differs from spec 10.6", Validity)
	}
}

func TestNewRejectsBadRunID(t *testing.T) {
	for _, id := range []string{
		"", strings.Repeat("a", MaxRunIDLength+1), "run 1", "run\n1", "run\x00", "runé", "a/b", "a,CN=x",
	} {
		if _, err := New(id, t0, nil); !errors.Is(err, ErrRunID) {
			t.Errorf("New(%q) = %v, want ErrRunID", id, err)
		}
	}
	if _, err := New(strings.Repeat("a", MaxRunIDLength), t0, nil); err != nil {
		t.Errorf("longest run id refused: %v", err)
	}
}

func TestEncodeLoadRoundTrip(t *testing.T) {
	c := mustNew(t)
	enc, err := c.EncodeKey()
	if err != nil {
		t.Fatal(err)
	}
	frame, err := json.Marshal(struct {
		Key EncodedKey `json:"key"`
	}{enc})
	if err != nil {
		t.Fatal(err)
	}
	var back struct {
		Key EncodedKey `json:"key"`
	}
	if err := json.Unmarshal(frame, &back); err != nil {
		t.Fatal(err)
	}
	l, err := Load(c.CertificatePEM(), back.Key, runID, t0.Add(time.Hour))
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	a, _ := c.Signer()
	b, _ := l.Signer()
	if !a.Equal(b) {
		t.Error("loaded key differs")
	}
}

func TestLoadRejects(t *testing.T) {
	c := mustNew(t)
	enc, _ := c.EncodeKey()
	other, _ := New("run_other", t0, nil)
	otherEnc, _ := other.EncodeKey()
	certPEM := c.CertificatePEM()

	p384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	p384DER, _ := x509.MarshalPKCS8PrivateKey(p384)
	rsaKey, _ := rsa.GenerateKey(rand.Reader, 1024)
	rsaDER, _ := x509.MarshalPKCS8PrivateKey(rsaKey)

	// A leaf-like certificate signed by itself but not a CA.
	notCA := selfSigned(t, &x509.Certificate{Subject: pkix.Name{CommonName: "Aviary Run " + runID}})
	// A CA without a path length limit.
	noPathLen := selfSigned(t, &x509.Certificate{
		Subject: pkix.Name{CommonName: "Aviary Run " + runID}, IsCA: true, BasicConstraintsValid: true,
		MaxPathLen: -1, KeyUsage: x509.KeyUsageCertSign,
	})

	cases := []struct {
		name string
		cert []byte
		key  EncodedKey
		id   string
		now  time.Time
		want error
	}{
		{"wrong run id", certPEM, enc, "run_other", t0, ErrCertificate},
		{"bad run id", certPEM, enc, "", t0, ErrRunID},
		{"key of another CA", certPEM, otherEnc, runID, t0, ErrMismatch},
		{"empty key", certPEM, "", runID, t0, ErrKey},
		{"oversized key", certPEM, EncodedKey(strings.Repeat("A", MaxEncodedKeyLength+4)), runID, t0, ErrKey},
		{"not base64", certPEM, "!!!!", runID, t0, ErrKey},
		{"unpadded base64", certPEM, EncodedKey(strings.TrimRight(string(enc), "=") + "x"), runID, t0, ErrKey},
		{"not PKCS8", certPEM, EncodedKey(base64.StdEncoding.EncodeToString([]byte("junk"))), runID, t0, ErrKey},
		{"P-384 key", certPEM, EncodedKey(base64.StdEncoding.EncodeToString(p384DER)), runID, t0, ErrKey},
		{"RSA key", certPEM, EncodedKey(base64.StdEncoding.EncodeToString(rsaDER)), runID, t0, ErrKey},
		{"expired", certPEM, enc, runID, t0.Add(Validity + time.Second), ErrExpired},
		{"not yet valid", certPEM, enc, runID, t0.Add(-time.Hour), ErrExpired},
		{"empty cert", nil, enc, runID, t0, ErrCertificate},
		{"oversized cert", bytes.Repeat([]byte("A"), MaxCertificatePEMLength+1), enc, runID, t0, ErrCertificate},
		{"two certs", append(append([]byte{}, certPEM...), certPEM...), enc, runID, t0, ErrCertificate},
		{"wrong PEM type", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: c.Certificate().Raw}), enc, runID, t0, ErrCertificate},
		{"not a CA", notCA, enc, runID, t0, ErrCertificate},
		{"no path length", noPathLen, enc, runID, t0, ErrCertificate},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := Load(tc.cert, tc.key, tc.id, tc.now)
			if !errors.Is(err, tc.want) {
				t.Fatalf("got %v, want %v", err, tc.want)
			}
			if strings.Contains(err.Error(), string(enc)) {
				t.Fatal("error text holds the key")
			}
		})
	}
}

func selfSigned(t *testing.T, tmpl *x509.Certificate) []byte {
	t.Helper()
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl.SerialNumber, _ = Serial(nil)
	tmpl.NotBefore = t0.Add(-time.Hour)
	tmpl.NotAfter = t0.Add(time.Hour)
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &k.PublicKey, k)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
}

func TestUnmarshalJSONBound(t *testing.T) {
	var e EncodedKey
	big := `"` + strings.Repeat("A", MaxEncodedKeyLength+1) + `"`
	if err := json.Unmarshal([]byte(big), &e); err == nil {
		t.Fatal("oversized key accepted")
	}
	if err := json.Unmarshal([]byte(`12`), &e); err == nil {
		t.Fatal("number accepted")
	}
}

// TestKeyNeverPrints is the secret-marker test: the key material must not appear in any fmt,
// slog or JSON output of the key types or of the CA.
func TestKeyNeverPrints(t *testing.T) {
	c := mustNew(t)
	enc, _ := c.EncodeKey()
	k, _ := c.Signer()
	der, _ := x509.MarshalPKCS8PrivateKey(k)
	raw, err := k.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	markers := []string{
		string(enc),
		string(enc)[20:60],
		fmt.Sprintf("%x", raw),
		fmt.Sprintf("%X", raw),
		new(big.Int).SetBytes(raw).String(),
		base64.StdEncoding.EncodeToString(raw),
		fmt.Sprintf("%x", der),
	}
	var logs bytes.Buffer
	log := slog.New(slog.NewTextHandler(&logs, nil))
	log.Info("x", "key", c.key, "enc", enc, "ca", c)
	jlog := slog.New(slog.NewJSONHandler(&logs, nil))
	jlog.Info("x", "key", c.key, "enc", enc, "ca", c)

	var outputs []string
	for _, v := range []any{c.key, &c.key, enc, &enc, c, *c, struct{ K Key }{c.key}, struct{ E EncodedKey }{enc}} {
		for _, verb := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%X", "%d", "%T"} {
			outputs = append(outputs, fmt.Sprintf(verb, v))
		}
	}
	outputs = append(outputs, fmt.Sprint(c.key), fmt.Sprintln(enc), c.String(), logs.String())
	if _, err := json.Marshal(c.key); err == nil {
		t.Error("Key marshalled to JSON")
	}
	for _, out := range outputs {
		for _, m := range markers {
			if strings.Contains(out, m) {
				t.Fatalf("output %q holds key material", out)
			}
		}
	}
	if !strings.Contains(fmt.Sprint(c.key), "redacted") {
		t.Error("no redaction text")
	}
}

func TestDrop(t *testing.T) {
	c := mustNew(t)
	c.Drop()
	if _, err := c.EncodeKey(); !errors.Is(err, ErrDropped) {
		t.Errorf("EncodeKey after Drop: %v", err)
	}
	if _, err := c.Signer(); !errors.Is(err, ErrDropped) {
		t.Errorf("Signer after Drop: %v", err)
	}
	if len(c.CertificatePEM()) == 0 {
		t.Error("certificate lost on Drop")
	}
}
