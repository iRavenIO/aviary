package provision

import (
	"bytes"
	"context"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"gitlab.com/koushamad/aviary/guest/linux/internal/clean"
)

// CommandRunner runs a command; Command is the real one.
type CommandRunner interface {
	Run(ctx context.Context, name string, args ...string) ([]byte, error)
}

// CA installs the build's CA certificate on configureBuild (spec 14.5) at
// clean.BuildCAPath, where cleanImage removes it again (spec 8.4 step 7).
type CA struct {
	// Root stands for "/": "/" in the guest, a temporary folder in tests.
	Root string
	// Runner refreshes the system's certificate store.
	Runner CommandRunner
}

// Install writes the certificate and refreshes the store. An empty
// certificate means the build has none, which is the M1 case (the build CA
// comes with M3); then Install does nothing.
//
// Spec is silent: what the guest checks. The text must be one or more PEM
// blocks of type CERTIFICATE that parse as X.509 certificates, with nothing
// else around them.
func (c *CA) Install(ctx context.Context, certificate string) error {
	if certificate == "" {
		return nil
	}
	if err := checkPEM([]byte(certificate)); err != nil {
		return err
	}
	path := filepath.Join(c.Root, filepath.FromSlash(clean.BuildCAPath))
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	tmp := path + ".new"
	if err := os.WriteFile(tmp, []byte(certificate), 0o644); err != nil {
		return err
	}
	if err := os.Chmod(tmp, 0o644); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if c.Runner == nil {
		return nil
	}
	if _, err := c.Runner.Run(ctx, "update-ca-certificates"); err != nil {
		return fmt.Errorf("update-ca-certificates: %w", err)
	}
	return nil
}

func checkPEM(rest []byte) error {
	count := 0
	for {
		// pem.Decode skips text before a block, so that is checked here.
		rest = bytes.TrimLeft(rest, " \t\r\n")
		if len(rest) == 0 {
			break
		}
		if !bytes.HasPrefix(rest, []byte("-----BEGIN ")) {
			return errors.New("the build CA holds text outside its PEM blocks")
		}
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil {
			return errors.New("the build CA holds a broken PEM block")
		}
		if block.Type != "CERTIFICATE" {
			return fmt.Errorf("the build CA holds a PEM block of type %q, not CERTIFICATE", block.Type)
		}
		if _, err := x509.ParseCertificate(block.Bytes); err != nil {
			return fmt.Errorf("the build CA is not a valid certificate: %w", err)
		}
		count++
	}
	if count == 0 {
		return errors.New("the build CA holds no PEM certificate")
	}
	return nil
}
