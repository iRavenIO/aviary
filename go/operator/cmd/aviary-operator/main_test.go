package main

import (
	"os"
	"slices"
	"strings"
	"testing"
)

func TestOptions(t *testing.T) {
	image := "--keeper-image=r.example.com/k@sha256:" + strings.Repeat("a", 64)
	good := []string{image, "--max-runs=2", "--cluster-range=10.42.0.0/16", "--cluster-range=fd00::/48", "--api-server-range=192.0.2.10/32"}
	cfg, err := options(good)
	if err != nil || len(cfg.Ranges) != 2 || len(cfg.APIServer) != 1 || cfg.MaxRuns != 2 || cfg.System != "aviary-system" {
		t.Fatalf("%+v %v", cfg, err)
	}
	for name, args := range map[string][]string{
		"no image":      good[1:],
		"a tag":         append(slices.Clone(good[1:]), "--keeper-image=r.example.com/k:1"),
		"no ceiling":    {image, "--cluster-range=10.42.0.0/16", "--api-server-range=192.0.2.10/32"},
		"no ranges":     {image, "--max-runs=2", "--api-server-range=192.0.2.10/32"},
		"no API server": good[:4],
		"every address": append(slices.Clone(good), "--cluster-range=0.0.0.0/0"),
		"a word":        append(slices.Clone(good), "now"),
	} {
		if _, err := options(args); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestTheLoginOfARegistry(t *testing.T) {
	good := []string{"--keeper-image=r.example.com/k@sha256:" + strings.Repeat("a", 64), "--max-runs=2", "--cluster-range=10.42.0.0/16", "--api-server-range=192.0.2.10/32"}
	if cfg, err := options(good); err != nil || cfg.PullLogin != nil {
		t.Errorf("without a file: %q %v", cfg.PullLogin, err)
	}
	for text, fine := range map[string]bool{`{"auths":{"r.example.com":{"auth":"bWU6c2VjcmV0"}}}`: true, `{"auths":{}}`: false, `{}`: false, `the-secret`: false} {
		file := t.TempDir() + "/login.json"
		if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		cfg, err := options(append(slices.Clone(good), "--pull-login-file="+file))
		if fine != (err == nil) || fine && string(cfg.PullLogin) != text {
			t.Errorf("%s: %v", text, err)
		}
		if err != nil && strings.Contains(err.Error(), "the-secret") {
			t.Errorf("the error shows the file: %v", err)
		}
	}
	if _, err := options(append(good, "--pull-login-file=/not/there")); err == nil {
		t.Error("a file that is not there is taken")
	}
}
