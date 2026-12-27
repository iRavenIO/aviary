package front

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/run"
)

const key = "0123456789abcdef"

const body = `{"title":"t","labels":{"my_label":"a_b"},"program":{"kind":"command","argv":["true"]},"interaction":"none","life":"session","idle_minutes":5,` +
	`"settings":{"network.allow_all":false},"secrets":[{"name":"token","use":{"hosts":["example.com"],"header":"x"},"source":{"kubernetes_secret":{"name":"s","key":"k_v"}}}]}`

// cluster is an API server that keeps objects, with one user for each caller.
type cluster struct {
	mu      sync.Mutex
	objects map[string]map[string]any
	calls   []string
	// lost: the next request is carried out, and its answer does not come.
	lost bool
	fail int
	// between is done before a deletion reaches the API server.
	between func(found map[string]any)
}

type caller struct {
	*cluster
	name string
}

func (c caller) Do(_ context.Context, method, path string, body []byte) (int, []byte, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.calls = append(c.calls, method+" "+path)
	if strings.HasSuffix(path, "/selfsubjectreviews") {
		return 201, fmt.Appendf(nil, `{"status":{"userInfo":{"username":%q}}}`, c.name), nil
	}
	if c.fail != 0 {
		return c.fail, []byte(`{"reason":"X","message":"why"}`), nil
	}
	answer := func(status int, value any) (int, []byte, error) {
		if c.lost {
			c.lost = false
			return 0, nil, errors.New("the connection broke")
		}
		text, _ := json.Marshal(value)
		return status, text, nil
	}
	var in map[string]any
	_ = json.Unmarshal(body, &in)
	switch method {
	case http.MethodPost:
		found := false
		if path, found = strings.CutSuffix(path, "?fieldValidation=Strict"); !found {
			return answer(500, map[string]any{"message": "what the kind does not have would be lost"})
		}
		meta := in["metadata"].(map[string]any)
		at := path + "/" + meta["name"].(string)
		if c.objects[at] != nil {
			return answer(409, map[string]any{"reason": "AlreadyExists"})
		}
		meta["uid"], meta["resourceVersion"] = fmt.Sprint("uid-", len(c.calls)), "1"
		c.objects[at] = in
		return answer(201, in)
	case http.MethodPatch:
		path, strict := strings.CutSuffix(path, "?fieldValidation=Strict")
		found := c.objects[path]
		if found == nil {
			return answer(404, nil)
		}
		if c.between != nil {
			c.between(found)
		}
		wants, has := in["metadata"].(map[string]any), found["metadata"].(map[string]any)
		if wants["uid"] != has["uid"] || wants["resourceVersion"] != has["resourceVersion"] {
			return answer(409, map[string]any{"reason": "Conflict"})
		}
		if !strict || len(in) != 2 || len(wants) != 2 || fmt.Sprint(in["spec"]) != "map[stop:true]" {
			return answer(422, map[string]any{"message": "more than stop would change"})
		}
		found["spec"].(map[string]any)["stop"] = true
		return answer(200, found)
	}
	if found := c.objects[path]; found != nil {
		return answer(200, found)
	}
	return answer(404, nil)
}

func (c *cluster) as(name string) Front {
	return Front{API: caller{c, name}, Namespace: "team"}
}

func is(t *testing.T, err error, code run.Code) {
	t.Helper()
	var e *run.Error
	if !errors.As(err, &e) || e.Code != code {
		t.Errorf("%v and not %s", err, code)
	}
}

func TestOneKeyMakesOneRun(t *testing.T) {
	c := &cluster{objects: map[string]map[string]any{}}
	alice, ctx := c.as("alice"), t.Context()
	first, err := alice.Create(ctx, key, []byte(body))
	if err != nil || first.Replay || first.UID == "" || first.Creator != "alice" || first.Request != runkey.DigestOfRequest([]byte(body)) {
		t.Fatalf("%+v %v", first, err)
	}
	again, err := alice.Create(ctx, key, []byte(body))
	if err != nil || !again.Replay || again.UID != first.UID {
		t.Errorf("%+v %v", again, err)
	}
	// The digest is over the bytes, so a space is another request.
	for _, other := range []string{strings.Replace(body, `"true"`, `"false"`, 1), body + " "} {
		_, err = alice.Create(ctx, key, []byte(other))
		is(t, err, run.IdempotencyConflict)
	}
	// Another caller with the same key and the same request has a run of its own.
	if bob, err := c.as("bob").Create(ctx, key, []byte(body)); err != nil || bob.Replay || bob.UID == first.UID || bob.Creator != "bob" {
		t.Errorf("%+v %v", bob, err)
	}
	// Mallory was there first, with the name that Alice's next key gives, and the bytes that she will send.
	next := "fedcba9876543210"
	taken := c.as("mallory")
	text := fmt.Sprintf(`{"metadata":{"name":%q},"spec":{"createdBy":"mallory","requestDigest":%q}}`, nameOf("alice", next), runkey.DigestOfRequest([]byte(body)))
	if status, _, _ := taken.API.Do(ctx, "POST", taken.runs()+strict, []byte(text)); status != 201 {
		t.Fatal(status)
	}
	_, err = alice.Create(ctx, next, []byte(body))
	is(t, err, run.IdempotencyConflict)

	// The answer got lost. The second call finds what the first one made.
	third := "aaaaaaaaaaaaaaaa"
	broken := c.as("alice")
	c.lost = true
	before := len(c.objects)
	if _, err := broken.Create(ctx, third, []byte(body)); err == nil {
		t.Error("nobody heard an answer, and it says that the run was made")
	}
	if made, err := broken.Create(ctx, third, []byte(body)); err != nil || !made.Replay || len(c.objects) != before+1 {
		t.Errorf("%+v %v, %d objects", made, err, len(c.objects)-before)
	}
}

func TestTheSpecHasTheNamesOfTheKind(t *testing.T) {
	c := &cluster{objects: map[string]map[string]any{}}
	made, err := c.as("alice").Create(t.Context(), key, []byte(body))
	if err != nil {
		t.Fatal(err)
	}
	text, _ := json.Marshal(c.objects[c.as("").runs()+"/"+made.Name]["spec"])
	for _, want := range []string{`"idleMinutes":5`, `"my_label":"a_b"`, `"network.allow_all":false`, `"kubernetesSecret":{"key":"k_v","name":"s"}`, `"createdBy":"alice"`, `"requestDigest":"sha384:`} {
		if !strings.Contains(string(text), want) {
			t.Errorf("%s is not in %s", want, text)
		}
	}
	// Each member of a request has a place in the kind.
	contract, err := os.ReadFile("../../run/api.json")
	if err != nil {
		t.Fatal(err)
	}
	crd, err := os.ReadFile("../../kinds/crd/aviary.iraven.io_runs.yaml")
	if err != nil {
		t.Fatal(err)
	}
	var api struct {
		API struct {
			Components struct {
				Schemas map[string]struct {
					Properties map[string]any `json:"properties"`
				} `json:"schemas"`
			} `json:"components"`
		} `json:"api"`
	}
	if err := json.Unmarshal(contract, &api); err != nil {
		t.Fatal(err)
	}
	seen := 0
	for _, name := range []string{"RunRequest", "CommandProgram", "AgentProgram", "Inputs", "UploadedFiles", "ClonedFiles", "KubernetesSecretKey", "SecretRequest", "SlotUse", "HeaderUse", "ResultRequest"} {
		for member := range api.API.Components.Schemas[name].Properties {
			if name == "RunRequest" && (member == "notify" || member == "network_rules") || name == "ResultRequest" && member == "push" {
				continue // refused before
			}
			seen++
			if !regexp.MustCompile(`(?m)^ +` + camel(member) + `:$`).Match(crd) {
				t.Errorf("%s.%s has no place in the kind Run", name, member)
			}
		}
	}
	if seen < 30 {
		t.Error("only", seen, "members were compared")
	}
}

func TestWhatIsRefused(t *testing.T) {
	c := &cluster{objects: map[string]map[string]any{}}
	alice, ctx := c.as("alice"), t.Context()
	for _, one := range []struct {
		code      run.Code
		key, body string
	}{
		{run.InvalidRequest, "short", body}, {run.InvalidRequest, key + "/../x", body}, {run.InvalidRequest, key, `{}`}, {run.InvalidRequest, key, body + body},
		{run.InvalidRequest, key, strings.Replace(body, `{"title"`, `{"created_by":"root","title"`, 1)},
		{run.InvalidRequest, key, strings.Replace(body, `{"title"`, `{"createdBy":"root","title"`, 1)},
		{run.NotOffered, key, strings.Replace(body, `{"title"`, `{"network_rules":[{"a":1}],"title"`, 1)},
		{run.TooLarge, key, body + strings.Repeat(" ", run.MaxRequestBytes)},
	} {
		_, err := alice.Create(ctx, one.key, []byte(one.body))
		is(t, err, one.code)
	}
	if len(c.calls) != 0 {
		t.Error("the cluster heard of it", c.calls)
	}
	for status, code := range map[int]run.Code{401: run.InvalidAccess, 403: run.Forbidden, 422: run.InvalidRequest, 429: run.RateLimited, 500: run.Unavailable, 302: run.Unavailable} {
		c.fail = status
		_, err := alice.Create(ctx, key, []byte(body))
		is(t, err, code)
	}
	c.fail = 0
	alice.Namespace = "team/../kube-system"
	_, err := alice.Create(ctx, key, []byte(body))
	is(t, err, run.InvalidRequest)
}

func TestARunThatWaitsIsWithdrawn(t *testing.T) {
	c := &cluster{objects: map[string]map[string]any{}}
	alice, ctx := c.as("alice"), t.Context()
	made, err := alice.Create(ctx, key, []byte(body))
	if err != nil {
		t.Fatal(err)
	}
	if err := alice.Access(ctx, made, []byte("public"), 60); err != nil {
		t.Error(err)
	}
	is(t, alice.Access(ctx, made, nil, mostMinutes+1), run.InvalidRequest)
	at := alice.runs() + "/" + made.Name
	c.objects[at]["status"] = map[string]any{"id": "run_01HZ0000000000000000000000", "state": "running"}
	if id, state, err := alice.Find(ctx, made); err != nil || id == "" || state != run.Running {
		t.Error(id, state, err)
	}
	is(t, alice.Withdraw(ctx, made), run.WrongState)
	c.objects[at]["status"] = map[string]any{"state": "waiting"}
	// Another run has the name by now.
	old := made
	old.UID = "uid-of-before"
	is(t, alice.Withdraw(ctx, old), run.RunNotFound)
	if err := alice.Withdraw(ctx, made); err != nil || c.objects[at]["spec"].(map[string]any)["stop"] != true {
		t.Error(err)
	}
	// It stays: a second call finds nothing to do, and a repeat of the create finds the run.
	if err := alice.Withdraw(ctx, made); err != nil {
		t.Error(err)
	}
	again, err := alice.Create(ctx, key, []byte(body))
	if err != nil || !again.Replay || again.UID != made.UID {
		t.Errorf("%+v %v", again, err)
	}
}

// The operator starts the run between the look at it and its deletion.
func TestARunThatBeginsIsNotWithdrawn(t *testing.T) {
	c := &cluster{objects: map[string]map[string]any{}}
	alice, ctx := c.as("alice"), t.Context()
	made, err := alice.Create(ctx, key, []byte(body))
	if err != nil {
		t.Fatal(err)
	}
	version := 1
	change := func(state string) func(map[string]any) {
		return func(found map[string]any) {
			version++
			found["metadata"].(map[string]any)["resourceVersion"] = fmt.Sprint(version)
			found["status"] = map[string]any{"state": state}
		}
	}
	at := alice.runs() + "/" + made.Name
	c.between = change("running")
	is(t, alice.Withdraw(ctx, made), run.WrongState)
	stopped := func() any { return c.objects[at]["spec"].(map[string]any)["stop"] }
	if stopped() != nil {
		t.Fatal("a run that has begun was stopped")
	}
	// It changes at each try, and never begins.
	change("waiting")(c.objects[at])
	c.between = change("waiting")
	before := len(c.calls)
	is(t, alice.Withdraw(ctx, made), run.Unavailable)
	if patches := strings.Count(strings.Join(c.calls[before:], " "), "PATCH "); patches != withdrawals {
		t.Error("tried", patches, "times")
	}
	c.between = nil
	if err := alice.Withdraw(ctx, made); err != nil || stopped() != true {
		t.Error(err)
	}
	// The API server may say it to any other call too.
	alice.API = conflict{}
	_, _, err = alice.Find(ctx, made)
	is(t, err, run.Unavailable)
}

type conflict struct{}

func (conflict) Do(context.Context, string, string, []byte) (int, []byte, error) {
	return http.StatusConflict, []byte(`{"reason":"Conflict"}`), nil
}

// endless answers each list with another page to come.
type endless struct{ pages int }

func (e *endless) Do(context.Context, string, string, []byte) (int, []byte, error) {
	e.pages++
	return http.StatusOK, []byte(`{"metadata":{"continue":"more"},"items":[]}`), nil
}

func TestByIDEndsWithAListThatDoesNot(t *testing.T) {
	api := &endless{}
	if _, _, err := (Front{API: api, Namespace: "team"}).ByID(t.Context(), "run_01HZ0000000000000000000000"); err == nil || api.pages != 50 {
		t.Error(api.pages, err)
	}
}
