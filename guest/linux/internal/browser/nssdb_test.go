package browser

import (
	"bytes"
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
)

func writeCA(t *testing.T, cn string, isCA bool) string {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: cn},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: isCA, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "ca.crt")
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

// fakeCertutil is an NSS database: certs are the DERs under the nickname.
type fakeCertutil struct {
	calls     []string
	certs     [][]byte
	addErr    error
	deleteErr bool   // -D fails while entries are left
	listed    []byte // replaces the -L -a output
}

func (f *fakeCertutil) run(_ context.Context, stdin []byte, name string, args ...string) ([]byte, error) {
	f.calls = append(f.calls, name+" "+strings.Join(args, " "))
	if len(args) < 7 || name != "runuser" || args[0] != "-u" || args[1] != BrowserUser || args[3] != "certutil" ||
		args[5] != "sql:"+NSSDir {
		return nil, errors.New("not certutil as browser")
	}
	switch args[6] {
	case "-D":
		if len(f.certs) == 0 {
			return []byte("certutil: could not find certificate named"), errors.New("exit 255")
		}
		if f.deleteErr {
			return []byte("SEC_ERROR_LOCKED"), errors.New("exit 255")
		}
		f.certs = f.certs[1:]
		return nil, nil
	case "-A":
		if f.addErr != nil {
			return []byte("SEC_ERROR_BAD_DATABASE\nmore"), f.addErr
		}
		f.certs = append(f.certs, stdin)
		return nil, nil
	case "-L":
		if len(f.certs) == 0 {
			return nil, errors.New("exit 255")
		}
		if f.listed != nil {
			return f.listed, nil
		}
		var out []byte
		for _, c := range f.certs {
			out = append(out, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c})...)
		}
		return out, nil
	}
	return nil, errors.New("unexpected")
}

func derOf(t *testing.T, path string) []byte {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := pem.Decode(raw)
	return b.Bytes
}

// The run CA goes into the browser's NSS database as the user
// browser, on stdin, older entries first removed, and the database then holds
// exactly that certificate.
func TestTrustRunCAImportsAsBrowser(t *testing.T) {
	path := writeCA(t, "Aviary Run r-1", true)
	old := derOf(t, writeCA(t, "Aviary Run r-0", true))
	f := &fakeCertutil{certs: [][]byte{old, old}}
	if err := TrustRunCA(context.Background(), f.run, path); err != nil {
		t.Fatal(err)
	}
	db := "runuser -u browser -- certutil -d sql:/var/lib/aviary-browser/.pki/nssdb "
	want := []string{
		db + "-D -n aviary-run", db + "-D -n aviary-run", db + "-D -n aviary-run", db + "-L -n aviary-run",
		db + "-A -t C,, -n aviary-run",
		db + "-L -n aviary-run -a",
	}
	if strings.Join(f.calls, "\n") != strings.Join(want, "\n") {
		t.Fatalf("calls:\n%s", strings.Join(f.calls, "\n"))
	}
	if len(f.certs) != 1 || !bytes.Equal(f.certs[0], derOf(t, path)) {
		t.Fatalf("database holds %d certificates", len(f.certs))
	}
	// Again: the same result (idempotent).
	if err := TrustRunCA(context.Background(), f.run, path); err != nil || len(f.certs) != 1 {
		t.Fatalf("second import: %v, %d certificates", err, len(f.certs))
	}
}

// Negative: a failed add, a delete that fails while an old CA is
// left, a listing that shows another certificate, a missing file, a link, two
// PEM blocks, or a certificate that is not the run CA all refuse, so the
// browser does not start.
func TestTrustRunCARefuses(t *testing.T) {
	path := writeCA(t, "Aviary Run r-1", true)
	other := derOf(t, writeCA(t, "Aviary Run r-0", true))
	err := TrustRunCA(context.Background(), (&fakeCertutil{addErr: errors.New("exit 255")}).run, path)
	if err == nil || !strings.Contains(err.Error(), "SEC_ERROR_BAD_DATABASE") || strings.Contains(err.Error(), "more") {
		t.Fatalf("failed add: %v", err)
	}
	if err := TrustRunCA(context.Background(), (&fakeCertutil{certs: [][]byte{other}, deleteErr: true}).run, path); err == nil {
		t.Fatal("an old CA that could not be removed was kept")
	}
	listed := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: other})
	if err := TrustRunCA(context.Background(), (&fakeCertutil{listed: listed}).run, path); err == nil {
		t.Fatal("a listing of another certificate was accepted")
	}
	two := append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: derOf(t, path)}), listed...)
	if err := TrustRunCA(context.Background(), (&fakeCertutil{listed: two}).run, path); err == nil {
		t.Fatal("two certificates under the nickname were accepted")
	}
	dir := t.TempDir()
	link := filepath.Join(dir, "link.crt")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	twoBlocks := filepath.Join(dir, "two.crt")
	first, _ := os.ReadFile(writeCA(t, "Evil Root", true))
	second, _ := os.ReadFile(path)
	if err := os.WriteFile(twoBlocks, append(first, second...), 0o644); err != nil {
		t.Fatal(err)
	}
	extra := filepath.Join(dir, "extra.crt")
	if err := os.WriteFile(extra, append(second, first...), 0o644); err != nil {
		t.Fatal(err)
	}
	junk := filepath.Join(dir, "junk.crt")
	if err := os.WriteFile(junk, []byte("not pem"), 0o644); err != nil {
		t.Fatal(err)
	}
	for name, p := range map[string]string{
		"missing":    filepath.Join(dir, "none.crt"),
		"link":       link,
		"two blocks": twoBlocks,
		"extra":      extra,
		"junk":       junk,
		"not CA":     writeCA(t, "Aviary Run r-1", false),
		"other":      writeCA(t, "Evil Root", true),
	} {
		f := &fakeCertutil{}
		if err := TrustRunCA(context.Background(), f.run, p); err == nil || len(f.calls) != 0 {
			t.Fatalf("%s: err %v, calls %q", name, err, f.calls)
		}
	}
}
