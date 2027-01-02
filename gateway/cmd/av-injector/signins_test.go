package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
)

func TestWhereASignInGoes(t *testing.T) {
	got, err := readSignIns("../../../apps/Aviary/Resources/agents")
	if err != nil {
		t.Fatal(err)
	}
	for way, want := range map[inject.SignIn]inject.SignInUse{
		{Slot: "anthropic", Choice: "api-key"}: {Host: "api.anthropic.com", Header: "x-api-key", Format: "{secret}"},
		{Slot: "openai", Choice: "api-key"}:    {Host: "api.openai.com", Header: "Authorization", Format: "Bearer {secret}"},
	} {
		if got[way] != want {
			t.Errorf("%v: %+v", way, got[way])
		}
	}
	dir := t.TempDir()
	if got, err := readSignIns(filepath.Join(dir, "none")); err != nil || len(got) != 0 {
		t.Errorf("without a folder: %v %v", got, err)
	}
	for name, host := range map[string]string{"a": "one.example.test", "b": "two.example.test"} {
		text := `{"credentials":[{"slot":"s","hosts":["` + host + `"],"choices":[{"id":"key","header":"x-key","format":"{secret}"}]}]}`
		if err := os.WriteFile(filepath.Join(dir, name+".json"), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := readSignIns(dir); err == nil {
		t.Error("two definitions send one sign-in to two hosts")
	}
}
