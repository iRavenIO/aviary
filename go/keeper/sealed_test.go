package keeper

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

var standKey = base64.StdEncoding.EncodeToString(append([]byte{4}, make([]byte, 1664)...))

// sealedJSON is a secret without a source, and canonical what its value is bound to.
const (
	sealedJSON = `{"name":"a","use":{"hosts":["api.example.com"],"header":"x-api-key","variable":"KEY"}}`
	canonical  = `{"name":"a","use":{"header":"x-api-key","hosts":["api.example.com"],"variable":"KEY"}}`
)

func sealedBody() string {
	return `{"enc":"` + base64.StdEncoding.EncodeToString(make([]byte, 1665)) + `","ciphertext":"` + base64.StdEncoding.EncodeToString(make([]byte, 40)) + `"}`
}

func sealedValue(t *testing.T) (s run.SealedSecret) {
	t.Helper()
	if err := json.Unmarshal([]byte(sealedBody()), &s); err != nil {
		t.Fatal(err)
	}
	return s
}

func opened(slot string, good bool) func(map[string]any) pod.Message {
	return func(map[string]any) pod.Message { return pod.SecretOpened{Slot: slot, Opened: good} }
}

func (h *helpers) opens(what func(map[string]any) pod.Message) {
	e := h.ends["injector"]
	e.mu.Lock()
	defer e.mu.Unlock()
	e.opens = what
}

func TestASealedSecretOverTheCalls(t *testing.T) {
	t.Parallel()
	change, h, _ := withCalls(t)
	b := newBench(t, withSecrets(`"run.network.allow":["api.example.com"]`, sealedJSON), &guest{onStart: func(g *guest, _ link.Start) { g.run("", "", 0) }}, change)
	b.until(run.Waiting)
	path := "/runs/" + b.cfg.Run.ID
	put := func() (int, map[string]any) { return h.call(&bob, http.MethodPut, path+"/secrets/a", "", sealedBody()) }

	// Nobody has the key yet, so no value can be for it.
	if status, out := put(); status == http.StatusOK || codeOf(out) != string(run.SecretUnreadable) {
		t.Errorf("a value before the key: %d %v", status, out)
	}
	for range 2 {
		status, out := h.call(&bob, http.MethodGet, path+"/sealing-key", "", "")
		text, _ := out["statement"].(string)
		statement, _ := base64.StdEncoding.DecodeString(text)
		signatures, _ := json.Marshal(out["signatures"])
		if status != http.StatusOK || string(statement) != `{"keys":["`+standKey+`"]}` || string(signatures) != `[{"alg":"ML-DSA-87","key_id":"sha384:aa","signature":"AA=="}]` {
			t.Fatalf("%d %s %s", status, statement, signatures)
		}
	}
	b.h.opens(opened("a", false))
	if status, out := put(); status == http.StatusOK || codeOf(out) != string(run.SecretUnreadable) {
		t.Errorf("a value that does not open: %d %v", status, out)
	}
	if status, out := h.call(&bob, http.MethodPut, path+"/secrets/b", "", sealedBody()); codeOf(out) != string(run.NotFound) {
		t.Errorf("another name: %d %v", status, out)
	}
	if status, out := h.call(&bob, http.MethodPut, path+"/secrets/a", "", `{"enc":"","ciphertext":""}`); codeOf(out) != string(run.SecretUnreadable) {
		t.Errorf("no value: %d %v", status, out)
	}
	if r, _ := b.k.Driver().Run(); r.State != run.Waiting {
		t.Fatal(r.State)
	}
	var bound []string
	b.h.opens(func(body map[string]any) pod.Message {
		bound = append(bound, body["for"].(string))
		return pod.SecretOpened{Slot: "a", Opened: true}
	})
	if status, out := put(); status != http.StatusOK || out["state"] != "held" {
		t.Fatalf("%d %v", status, out)
	}
	b.ends(run.Completed, run.EndExited)
	if len(bound) != 1 || bound[0] != canonical {
		t.Error("bound to", bound)
	}
	if kinds := b.h.ends["injector"].kinds(); strings.Count(kinds, "make-sealing-key") != 1 || !strings.Contains(kinds, "sealed-secret injector-config") {
		t.Error(kinds)
	}
	text := b.core.text()
	if !strings.Contains(text, `"note":"secret"`) || !strings.Contains(text, `"sealed":true`) || strings.Contains(text, sealedValue(t).Ciphertext) {
		t.Error("the record of the start is not about the sealed key")
	}
}

func TestTheKeeperTakesNoValueAfterTheStart(t *testing.T) {
	t.Parallel()
	b := newBench(t, withSecrets(`"run.network.allow":["api.example.com"]`, sealedJSON), &guest{onStart: stays}, nil)
	b.until(run.Waiting)
	if _, err := b.k.sealingKey(context.Background()); err != nil {
		t.Fatal(err)
	}
	b.h.opens(opened("a", true))
	if _, err := b.k.Driver().PutSecret(context.Background(), "a", sealedValue(t)); err != nil {
		t.Fatal(err)
	}
	b.until(run.Running)
	before := b.h.ends["injector"].kinds()
	wrong := &run.Error{Code: run.WrongState}
	if _, err := b.k.sealingKey(context.Background()); !errors.Is(err, wrong) {
		t.Error(err)
	}
	// The driver refuses it. The gateway does too, for a value that was on its way when the run went on.
	if _, err := b.k.Driver().PutSecret(context.Background(), "a", sealedValue(t)); !errors.Is(err, wrong) {
		t.Error(err)
	}
	if err := b.k.gateway.Secret(context.Background(), "a", sealedValue(t)); !errors.Is(err, wrong) {
		t.Error(err)
	}
	if _, err := b.k.gateway.sealingKey(context.Background()); !errors.Is(err, wrong) {
		t.Error(err)
	}
	if after := b.h.ends["injector"].kinds(); after != before {
		t.Errorf("the injector got %s", after)
	}
}

func TestAnAnswerAboutAnotherSecretIsAFault(t *testing.T) {
	t.Parallel()
	b := newBench(t, withSecrets(`"run.network.allow":["api.example.com"]`, sealedJSON), &guest{onStart: stays}, nil)
	b.until(run.Waiting)
	if _, err := b.k.sealingKey(context.Background()); err != nil {
		t.Fatal(err)
	}
	b.h.opens(opened("b", true))
	if _, err := b.k.Driver().PutSecret(context.Background(), "a", sealedValue(t)); !errors.Is(err, ErrHelper) {
		t.Error(err)
	}
	b.over()
	if b.run.State != run.Interrupted {
		t.Error(b.run.State)
	}
}
