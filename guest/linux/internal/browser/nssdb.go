package browser

import (
	"bytes"
	"context"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"syscall"
)

// Chromium on Linux trusts the NSS database in its home, not the system
// bundle, so the run CA goes there before Chromium starts.
const (
	// NSSDir is the browser user's NSS database; the image makes it empty.
	NSSDir = HomeDir + "/.pki/nssdb"
	// RunCAPath is where the guest writes the run CA it gets in
	// configureRun, before update-ca-certificates puts it in the system
	// bundle (provision.CA.Install, clean.BuildCAPath).
	RunCAPath = "/usr/local/share/ca-certificates/aviary-build-ca.crt"
	// RunCANick is the run CA's nickname in the NSS database.
	RunCANick = "aviary-run"
	// runCAPrefix starts the run CA's common name, "Aviary Run <run id>"
	// (gateway/internal/ca/ca.go:36).
	runCAPrefix = "Aviary Run "
	// nssReplaceMax bounds the removal of older entries of RunCANick.
	nssReplaceMax = 8
)

// CommandRunner runs one program as root with stdin and returns its combined
// output. Tests give a fake.
type CommandRunner func(ctx context.Context, stdin []byte, name string, args ...string) ([]byte, error)

// TrustRunCA puts the run CA at caPath into the browser's NSS database as
// the user browser, replacing older ones, and checks that the database then
// holds exactly that certificate under RunCANick. An error means Chromium
// must not start: without the CA every page through the gateway fails, and
// a half-done database is not used.
func TrustRunCA(ctx context.Context, run CommandRunner, caPath string) error {
	der, err := readRunCA(caPath)
	if err != nil {
		return fmt.Errorf("browser: the run CA at %s: %w", caPath, err)
	}
	certutil := func(stdin []byte, args ...string) ([]byte, error) {
		full := append([]string{"-u", BrowserUser, "--", "certutil", "-d", "sql:" + NSSDir}, args...)
		return run(ctx, stdin, "runuser", full...)
	}
	// Idempotent: every older entry of the nickname goes first. A delete
	// that fails while an entry is left keeps an old CA, so it refuses.
	gone := false
	for range nssReplaceMax {
		out, err := certutil(nil, "-D", "-n", RunCANick)
		if err != nil {
			// A failed delete ends the loop only if no entry is left.
			if _, lerr := certutil(nil, "-L", "-n", RunCANick); lerr == nil {
				return fmt.Errorf("browser: remove the old run CA from the NSS database: %w: %s", err, firstLine(out))
			}
			gone = true
			break
		}
	}
	if !gone {
		return errors.New("browser: the NSS database keeps older run CAs")
	}
	// The checked certificate goes in on stdin, so certutil never reads the
	// file again after the check.
	if out, err := certutil(der, "-A", "-t", "C,,", "-n", RunCANick); err != nil {
		return fmt.Errorf("browser: add the run CA to the NSS database: %w: %s", err, firstLine(out))
	}
	out, err := certutil(nil, "-L", "-n", RunCANick, "-a")
	if err != nil {
		return fmt.Errorf("browser: the run CA is not in the NSS database: %w: %s", err, firstLine(out))
	}
	blocks := pemCertificates(out)
	if len(blocks) != 1 || !bytes.Equal(blocks[0], der) {
		return fmt.Errorf("browser: the NSS database holds %d certificates named %s, not the run CA alone", len(blocks), RunCANick)
	}
	return nil
}

// readRunCA reads the run CA without following a link and checks it is
// one PEM certificate, a CA named "Aviary Run <run id>". It returns the DER.
func readRunCA(path string) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	if st, err := f.Stat(); err != nil || !st.Mode().IsRegular() {
		return nil, errors.New("not a regular file")
	}
	raw, err := io.ReadAll(io.LimitReader(f, 64<<10))
	if err != nil {
		return nil, err
	}
	block, rest := pem.Decode(raw)
	if block == nil || block.Type != "CERTIFICATE" {
		return nil, errors.New("not a PEM certificate")
	}
	if len(bytes.TrimSpace(rest)) != 0 {
		return nil, errors.New("more than one PEM block")
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return nil, err
	}
	if !cert.IsCA || !strings.HasPrefix(cert.Subject.CommonName, runCAPrefix) {
		return nil, errors.New("not the run CA")
	}
	return block.Bytes, nil
}

// pemCertificates returns the DER of every certificate block in out.
func pemCertificates(out []byte) [][]byte {
	var ders [][]byte
	for {
		var block *pem.Block
		block, out = pem.Decode(out)
		if block == nil {
			return ders
		}
		if block.Type == "CERTIFICATE" {
			ders = append(ders, block.Bytes)
		}
	}
}

func firstLine(out []byte) string {
	s, _, _ := strings.Cut(strings.TrimSpace(string(out)), "\n")
	return s
}
