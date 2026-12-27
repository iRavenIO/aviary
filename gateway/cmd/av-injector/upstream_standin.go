//go:build aviary_standin

package main

import (
	"github.com/iRavenIO/aviary/gateway/internal/inject"
	"github.com/iRavenIO/aviary/gateway/internal/standin"
)

// upstream answers every dial with the stand-in model server inside this
// process. The only connections this build opens are the two forwards to
// 127.0.0.1 (the Mac loopback and the registry cache), which do not use this
// dial and need a policy that allows them. It is made as av-injector-standin for the integration runner and is in no app bundle.
func upstream(cfg *inject.Config) error {
	s, err := standin.New(cfg.Logger.With("run", cfg.RunID))
	if err != nil {
		return err
	}
	cfg.Dial = s.Dial
	cfg.Roots = s.Roots
	cfg.LookupNetIP = s.LookupNetIP
	return nil
}
