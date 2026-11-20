package provision

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/clean"
	"gitlab.com/koushamad/aviary/guest/linux/internal/disk"
)

func TestCommandReturnsStandardOutput(t *testing.T) {
	out, err := Command{}.Run(context.Background(), "/bin/sh", "-c", "echo out; echo err >&2")
	if err != nil {
		t.Fatal(err)
	}
	if string(out) != "out\n" {
		t.Fatalf("output %q", out)
	}
}

func TestCommandCombined(t *testing.T) {
	out, err := Command{Combined: true}.Run(context.Background(), "/bin/sh", "-c", "echo out; echo err >&2")
	if err != nil {
		t.Fatal(err)
	}
	if string(out) != "out\nerr\n" {
		t.Fatalf("output %q", out)
	}
}

func TestCommandExitErrorCarriesTheCode(t *testing.T) {
	out, err := Command{}.Run(context.Background(), "/bin/sh", "-c", "echo NOCHANGE; echo bad >&2; exit 3")
	var ee *disk.ExitError
	if !errors.As(err, &ee) {
		t.Fatalf("error %v (%T)", err, err)
	}
	if ee.Code != 3 || ee.Output != "bad\n" || string(out) != "NOCHANGE\n" {
		t.Fatalf("exit error %+v, output %q", ee, out)
	}

	_, err = Command{Combined: true}.Run(context.Background(), "/bin/sh", "-c", "echo NOCHANGE; exit 1")
	if !errors.As(err, &ee) || ee.Code != 1 || ee.Output != "NOCHANGE\n" {
		t.Fatalf("combined exit error %v", err)
	}
}

func TestCommandMissingIsNotAnExitError(t *testing.T) {
	_, err := Command{}.Run(context.Background(), filepath.Join(t.TempDir(), "missing"))
	var ee *disk.ExitError
	if err == nil || errors.As(err, &ee) {
		t.Fatalf("error %v", err)
	}
}

type recorder struct{ calls []string }

func (r *recorder) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	r.calls = append(r.calls, strings.Join(append([]string{name}, args...), " "))
	return nil, nil
}

func testCertificate(t *testing.T) string {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Aviary test build CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

func TestCAInstall(t *testing.T) {
	root := t.TempDir()
	rec := &recorder{}
	ca := &CA{Root: root, Runner: rec}
	cert := testCertificate(t)
	if err := ca.Install(context.Background(), cert); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, clean.BuildCAPath)
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != cert {
		t.Fatal("the installed certificate differs")
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o644 {
		t.Errorf("mode %o", info.Mode().Perm())
	}
	if len(rec.calls) != 1 || rec.calls[0] != "update-ca-certificates" {
		t.Errorf("calls %v", rec.calls)
	}

	// cleanImage removes it again (spec 8.4 step 7).
	if _, err := (&clean.Cleaner{Root: root}).Clean(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("the build CA survived the cleanup: %v", err)
	}
}

func TestCAEmptyDoesNothing(t *testing.T) {
	root := t.TempDir()
	rec := &recorder{}
	if err := (&CA{Root: root, Runner: rec}).Install(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, clean.BuildCAPath)); !os.IsNotExist(err) {
		t.Fatalf("a file was written: %v", err)
	}
	if len(rec.calls) != 0 {
		t.Fatalf("calls %v", rec.calls)
	}
}

func TestCARefusesWhatIsNotACertificate(t *testing.T) {
	cert := testCertificate(t)
	cases := map[string]string{
		"not PEM":        "hello",
		"text before":    "junk\n" + cert,
		"text after":     cert + "junk\n",
		"private key":    "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n",
		"broken block":   "-----BEGIN CERTIFICATE-----\nAAAA\n",
		"not a cert DER": string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte("nope")})),
	}
	for name, text := range cases {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			rec := &recorder{}
			if err := (&CA{Root: root, Runner: rec}).Install(context.Background(), text); err == nil {
				t.Fatal("accepted")
			}
			if _, err := os.Stat(filepath.Join(root, clean.BuildCAPath)); !os.IsNotExist(err) {
				t.Fatalf("a file was written: %v", err)
			}
			if len(rec.calls) != 0 {
				t.Fatalf("calls %v", rec.calls)
			}
		})
	}
	// Two certificates in one file are a chain and are accepted.
	if err := (&CA{Root: t.TempDir()}).Install(context.Background(), cert+cert); err != nil {
		t.Fatal(err)
	}
}
