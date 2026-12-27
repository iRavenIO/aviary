//go:build aviary_standin

// This file takes the place of gateway/cmd/av-injector/upstream_standin.go in the one build of secret_test.go.
package main

import (
	"os"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
	"github.com/iRavenIO/aviary/gateway/internal/standin"
)

// upstream is as with the tag aviary_standin, and reads the folder of the values with the reader of a pod. The
// injector takes --given in a pod only, and a test on one machine has no pod.
func upstream(cfg *inject.Config) error {
	s, err := standin.New(cfg.Logger.With("run", cfg.RunID))
	if err != nil {
		return err
	}
	cfg.Dial = s.Dial
	cfg.Roots = s.Roots
	cfg.LookupNetIP = s.LookupNetIP
	if folder := os.Getenv("AVIARY_TEST_GIVEN"); folder != "" {
		return readPod(folder, cfg)
	}
	return nil
}
