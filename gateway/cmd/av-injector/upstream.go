//go:build !aviary_standin

package main

import (
	"crypto/x509"
	"fmt"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
)

// upstream sets how the injector reaches the network: the guarded dial and
// the system certificate roots. The integration runner alone builds this
// command with the tag aviary_standin, which takes upstream_standin.go in
// place of this file; no flag, frame or variable selects it.
func upstream(cfg *inject.Config) error {
	roots, err := x509.SystemCertPool()
	if err != nil {
		return fmt.Errorf("system certificate roots: %w", err)
	}
	cfg.Dial = inject.GuardDial
	cfg.Roots = roots
	return nil
}
