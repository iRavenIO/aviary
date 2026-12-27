package client

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/client/internal/stand"
)

func kept(name string) Secret {
	return Secret{Name: name, Use: SecretUse{Hosts: []string{"a.example.com"}, Header: "x-key"},
		Source: &SecretSource{KubernetesSecret: KubernetesSecretKey{Name: "team-key", Key: "value"}}}
}

// The request of a secret whose value the client sends is what it was.
func TestASecretWithoutASource(t *testing.T) {
	text, _ := json.Marshal(Secret{Name: "npm", Use: SecretUse{Hosts: []string{"a.example.com"}, Header: "x-key"}})
	if string(text) != `{"name":"npm","use":{"hosts":["a.example.com"],"header":"x-key"}}` {
		t.Errorf("%s", text)
	}
}

// Nothing is sealed or sent for a secret that is on the cluster, also not a value that the caller handed over, and such
// a run needs nothing that only sealing needs.
func TestASecretOnTheClusterIsNotSent(t *testing.T) {
	core, a, p := reached(t)
	c := opened(t, p)
	request := aRequest
	request.Secrets = []Secret{kept("model")}
	run, err := c.Create(t.Context(), request, "0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	spec, _ := json.Marshal(a.spec["secrets"])
	if !strings.Contains(string(spec), `"source":{"kubernetesSecret":{"key":"value","name":"team-key"}}`) {
		t.Errorf("%s", spec)
	}
	before := len(core.calls())
	if err := c.SendSecrets(t.Context(), run, request.Secrets, map[string][]byte{"model": []byte("a-value-by-mistake")}); err != nil || len(core.calls()) != before {
		t.Error(err, core.calls()[before:])
	}

	s := stand.New(t, fixtures)
	s.Preparing = 0
	place := Place{}
	if place, err = ReadPlace(s.File(s.Core)); err != nil {
		t.Fatal(err)
	}
	other := opened(t, place)
	mixed := aRequest
	mixed.Secrets = []Secret{kept("model"), {Name: "npm", Use: SecretUse{Hosts: []string{"npm.example.com"}, Header: "authorization"}}}
	run, err = other.Create(t.Context(), mixed, "0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	if err := other.SendSecrets(t.Context(), run, mixed.Secrets, map[string][]byte{"npm": []byte("npm-value"), "model": []byte("a-value-by-mistake")}); err != nil {
		t.Fatal(err)
	}
	if got := s.Secrets(); len(got) != 1 || got["npm"] != "npm-value" {
		t.Error(got)
	}
}

func TestTheSecretsOfACluster(t *testing.T) {
	_, a, p := reached(t)
	c := opened(t, p)
	const value = "stand-in-value-0123456789"
	if err := c.SetSecret(t.Context(), "anthropic", "api.anthropic.com", []byte(value)); err != nil {
		t.Fatal(err)
	}
	if err := c.ReplaceSecret(t.Context(), "anthropic", "", []byte("another-value")); err != nil {
		t.Fatal(err)
	}
	if got := a.secrets["anthropic"]["data"].(map[string]any)["value"]; got != base64.StdEncoding.EncodeToString([]byte("another-value")) {
		t.Error(got)
	}
	if err := c.RemoveSecret(t.Context(), "anthropic"); err != nil || len(a.secrets) != 0 {
		t.Error(err, a.secrets)
	}
}

func TestSecretsWithoutACluster(t *testing.T) {
	s := stand.New(t, fixtures)
	place, err := ReadPlace(s.File(s.Core))
	if err != nil {
		t.Fatal(err)
	}
	c := opened(t, place)
	for _, err := range []error{c.SetSecret(t.Context(), "s", "a.example.com", []byte("a-value-123")),
		c.ReplaceSecret(t.Context(), "s", "", []byte("a-value-123")), c.RemoveSecret(t.Context(), "s")} {
		if err == nil || strings.Contains(err.Error(), "a-value") {
			t.Error(err)
		}
	}
}
