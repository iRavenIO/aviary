package client

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client/internal/stand"
)

// aCluster is a made-up API server with the relay behind its proxy. It keeps what was written to it.
type aCluster struct {
	mu sync.Mutex
	// who is what the API server calls the caller, state what the operator wrote; id is empty until it did.
	who, id, state string
	spec           map[string]any
	name           string
	accesses       []map[string]any
	patches        int
	// secrets has each Secret by its name.
	secrets map[string]map[string]any
	// away sends every call of the API to another address.
	away string
}

const namespaced = "/apis/aviary.iraven.io/v1alpha1/namespaces/team/"

func (a *aCluster) object() map[string]any {
	spec := a.spec
	if a.name == "" {
		a.name = "r-1"
	}
	return map[string]any{
		"metadata": map[string]any{"name": a.name, "uid": "u-1", "resourceVersion": "7"},
		"spec":     spec,
		"status":   map[string]any{"id": a.id, "state": a.state},
	}
}

func (a *aCluster) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.away != "" {
		http.Redirect(w, r, a.away+r.URL.Path, http.StatusTemporaryRedirect)
		return
	}
	if r.Header.Get("Authorization") != "Bearer "+stand.Token {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	body, _ := io.ReadAll(r.Body)
	var sent map[string]any
	_ = json.Unmarshal(body, &sent)
	answer := func(status int, value any) {
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(value)
	}
	switch {
	case r.Method == http.MethodPost && r.URL.Path == "/apis/authentication.k8s.io/v1/selfsubjectreviews":
		answer(http.StatusCreated, map[string]any{"status": map[string]any{"userInfo": map[string]any{"username": a.who}}})
	case r.Method == http.MethodPost && r.URL.Path == namespaced+"runs":
		a.spec, _ = sent["spec"].(map[string]any)
		meta, _ := sent["metadata"].(map[string]any)
		a.name, _ = meta["name"].(string)
		answer(http.StatusCreated, a.object())
	case r.Method == http.MethodGet && r.URL.Path == namespaced+"runs/"+a.name:
		answer(http.StatusOK, a.object())
	case r.Method == http.MethodGet && r.URL.Path == namespaced+"runs":
		answer(http.StatusOK, map[string]any{"items": []any{a.object()}})
	case r.Method == http.MethodPatch && r.URL.Path == namespaced+"runs/"+a.name:
		a.patches++
		answer(http.StatusOK, a.object())
	case r.Method == http.MethodPost && r.URL.Path == namespaced+"runaccesses":
		spec, _ := sent["spec"].(map[string]any)
		a.accesses = append(a.accesses, spec)
		answer(http.StatusCreated, map[string]any{})
	case r.Method == http.MethodPost && r.URL.Path == secretsAt:
		meta, _ := sent["metadata"].(map[string]any)
		name, _ := meta["name"].(string)
		if a.secrets[name] != nil {
			answer(http.StatusConflict, map[string]any{"reason": "AlreadyExists"})
			return
		}
		meta["uid"], meta["resourceVersion"] = "u-s", "1"
		a.secrets = map[string]map[string]any{name: sent}
		answer(http.StatusCreated, sent)
	case strings.HasPrefix(r.URL.Path, secretsAt+"/") && a.secrets[strings.TrimPrefix(r.URL.Path, secretsAt+"/")] != nil:
		name := strings.TrimPrefix(r.URL.Path, secretsAt+"/")
		found := a.secrets[name]
		switch r.Method {
		case http.MethodPatch:
			found["data"] = sent["data"]
		case http.MethodDelete:
			delete(a.secrets, name)
		}
		answer(http.StatusOK, found)
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

const secretsAt = "/api/v1/namespaces/team/secrets"

// reached gives a core, a cluster in front of it, and the place of somebody who reaches it directly.
func reached(t *testing.T) (*aCore, *aCluster, Place) {
	t.Helper()
	keys := stand.TestKeys(t, fixtures, 0)
	c := newCore(t, keys)
	a := &aCluster{who: "alice", id: stand.Run, state: "waiting"}
	relay := relayTo(t, c.address)
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/v1/namespaces/aviary-system/") {
			relay(w, r)
			return
		}
		a.ServeHTTP(w, r)
	}))
	server.Config.ErrorLog = log.New(io.Discard, "", 0)
	server.StartTLS()
	t.Cleanup(server.Close)
	p := c.place(t, keys)
	p.Server, p.API, p.Namespace = "", server.URL, "team"
	p.Relay = server.URL + "/api/v1/namespaces/aviary-system/services/relay:session/proxy"
	dir := t.TempDir()
	p.CAFile, p.TokenFile = filepath.Join(dir, "ca.pem"), filepath.Join(dir, "token")
	for path, text := range map[string]string{p.CAFile: pemOf(server.Certificate().Raw), p.TokenFile: stand.Token + "\n"} {
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return c, a, p
}

func opened(t *testing.T, p Place) *Client {
	t.Helper()
	c, err := p.Open()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(c.Close)
	c.pause = time.Millisecond
	return c
}

var aRequest = Request{Program: Program{Kind: "command", Argv: []string{"true"}}, Interaction: "none", Life: "task"}

func TestARunIsWrittenToACluster(t *testing.T) {
	core, a, p := reached(t)
	c := opened(t, p)
	run, err := c.Create(t.Context(), aRequest, "0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	if run.ID != stand.Run || run.RequestDigest() == "" || run.RequestDigest() != a.spec["requestDigest"] || a.spec["createdBy"] != "alice" {
		t.Error(run.ID, run.RequestDigest(), a.spec)
	}
	if len(a.accesses) != 1 || a.accesses[0]["publicKey"] != core.public || a.accesses[0]["role"] != "use" || a.accesses[0]["createdBy"] != "alice" {
		t.Error("the access is not for this client's key:", a.accesses)
	}
	if got, err := c.Get(t.Context(), run.ID); err != nil || got.State != "running" {
		t.Error("the session with the core does not work:", err)
	}
	if err := c.Renew(t.Context(), run.ID); err != nil || len(a.accesses) != 2 {
		t.Error("renew:", err, len(a.accesses))
	}
}

// The core learns of a run after the operator does. Whoever has a run from Create can ask the core for it at once.
func TestTheCoreLearnsOfARunLater(t *testing.T) {
	core, _, p := reached(t)
	core.unknown = 3
	c := opened(t, p)
	run, err := c.Create(t.Context(), aRequest, "0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	if got, err := c.Get(t.Context(), run.ID); err != nil || got.State != "running" || len(core.calls()) != 5 {
		t.Error("the core did not know the run yet:", err, len(core.calls()))
	}
}

func TestTheClusterKnowsAnotherName(t *testing.T) {
	_, a, p := reached(t)
	p.CreatedBy = "mallory"
	if _, err := opened(t, p).Create(t.Context(), aRequest, ""); err == nil || len(a.accesses) != 0 {
		t.Error("a run under another name got an access:", err)
	}
}

// Without the id of the operator there is no run to speak of, and the wait ends.
func TestTheOperatorDoesNotTakeUpARun(t *testing.T) {
	_, a, p := reached(t)
	a.id = ""
	ctx, cancel := context.WithTimeout(t.Context(), 300*time.Millisecond)
	defer cancel()
	if run, err := opened(t, p).Create(ctx, aRequest, ""); err == nil || run.ID != "" {
		t.Error(run.ID, err)
	}
}

// The proof of who calls goes to the API server of the place and nowhere else.
func TestAnAPIServerThatSendsAway(t *testing.T) {
	_, a, p := reached(t)
	var heard []string
	other := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		heard = append(heard, r.Header.Get("Authorization"))
	}))
	t.Cleanup(other.Close)
	a.away = other.URL
	if _, err := opened(t, p).Create(t.Context(), aRequest, ""); err == nil || len(heard) != 0 {
		t.Error("the redirect was followed:", heard, err)
	}
}

func TestAStopBeforeAKeeper(t *testing.T) {
	core, a, p := reached(t)
	c := opened(t, p)
	run, err := c.Stop(t.Context(), stand.Run)
	if err != nil || run.ID != stand.Run || a.patches != 1 || len(core.calls()) != 0 {
		t.Error("a waiting run is withdrawn on the cluster:", err, a.patches, len(core.calls()))
	}
	a.state = "running"
	_, err = c.Stop(t.Context(), stand.Run)
	if a.patches != 1 || len(core.calls()) != 1 || err == nil { // the made-up core has no stop
		t.Error("a run that began is stopped by its keeper:", err, a.patches, len(core.calls()))
	}
}

func TestPlacesOfACluster(t *testing.T) {
	_, _, good := reached(t)
	for name, change := range map[string]func(*Place){
		"no namespace":          func(p *Place) { p.Namespace = "" },
		"no relay":              func(p *Place) { p.Relay, p.Server = "", "https://127.0.0.1:1" },
		"a relay elsewhere":     func(p *Place) { p.Relay = "https://other.example.com/relay" },
		"a relay beside":        func(p *Place) { p.Relay = p.API + "1/relay" },
		"an api over http":      func(p *Place) { p.API = "http://cluster.example.com"; p.Relay = p.API + "/relay" },
		"an api with a user":    func(p *Place) { p.API = strings.Replace(p.API, "//", "//a@", 1) },
		"no key of this client": func(p *Place) { p.KeyFile, p.Relay, p.Server = "", "", "https://127.0.0.1:1" },
	} {
		p := good
		change(&p)
		if _, err := p.Open(); err == nil {
			t.Error(name, "was taken")
		}
	}
}
