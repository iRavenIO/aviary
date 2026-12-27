// Package front makes a run on a cluster that a client reaches directly, with the rights of the person at the client:
// what the run API calls createRun, and stopRun before a keeper is there.
//
// No service of ours is in between. The admission rule of the chart stamps who creates the run, and the operator takes
// it from there. The client then opens a session with the access that it gets here.
package front

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	group  = "/apis/aviary.iraven.io/v1alpha1"
	kind   = "aviary.iraven.io/v1alpha1"
	policy = group + "/clusterpolicies"
	// mostMinutes is the longest life of an access.
	mostMinutes = 24 * 60
)

// API sends one request to the API server and gives the status and the body. The client has the address, the
// certificate and the proof of who calls, for example from a kubeconfig. The body of a PATCH is a JSON merge patch and
// goes as `application/merge-patch+json`.
type API interface {
	Do(ctx context.Context, method, path string, body []byte) (status int, answer []byte, err error)
}

// Front makes runs in one namespace.
type Front struct {
	API       API
	Namespace string
}

// Made is a run that was created, now or by an earlier call with the same key.
type Made struct {
	// Name and UID are those of its object. Its id comes from the operator: see [Front.Find].
	Name, UID string
	// Creator is the name that the place stamped, and Request the digest of what was sent. A client that seals a secret
	// gives both to [runkey.Open].
	Creator, Request string
	// Replay: an earlier call made it.
	Replay bool
}

var (
	keyForm  = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)
	nameForm = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)
)

func refuse(code run.Code, message string, details map[string]any) error {
	return &run.Error{Code: code, Message: message, Details: details}
}

// Who gives the name that the API server knows the caller by.
func (f Front) Who(ctx context.Context) (string, error) {
	var out struct {
		Status struct {
			UserInfo struct {
				Username string `json:"username"`
			} `json:"userInfo"`
		} `json:"status"`
	}
	ask := []byte(`{"apiVersion":"authentication.k8s.io/v1","kind":"SelfSubjectReview"}`)
	if err := f.ask(ctx, http.MethodPost, "/apis/authentication.k8s.io/v1/selfsubjectreviews", ask, &out); err != nil {
		return "", err
	}
	if out.Status.UserInfo.Username == "" {
		return "", errors.New("front: the API server does not say who calls")
	}
	return out.Status.UserInfo.Username, nil
}

type object struct {
	Metadata struct {
		Name            string `json:"name"`
		UID             string `json:"uid"`
		ResourceVersion string `json:"resourceVersion"`
		Deletion        string `json:"deletionTimestamp"`
	} `json:"metadata"`
	Spec struct {
		CreatedBy string `json:"createdBy"`
		Request   string `json:"requestDigest"`
		Stop      bool   `json:"stop"`
	} `json:"spec"`
	Status struct {
		ID    string    `json:"id"`
		State run.State `json:"state"`
	} `json:"status"`
}

// Create makes a run from the body of createRun, whose exact bytes its digest is over. With the same key and the same
// bytes a second call finds the first run. Another body under the key is refused.
func (f Front) Create(ctx context.Context, key string, body []byte) (Made, error) {
	if !keyForm.MatchString(key) {
		return Made{}, refuse(run.InvalidRequest, "An idempotency key has 16 to 128 letters, digits, - and _.", map[string]any{"member": "idempotency-key"})
	}
	request, _, err := run.ParseRequest(body)
	if err != nil {
		return Made{}, err
	}
	for member, there := range map[string]bool{"notify": request.Notify != nil, "network_rules": len(request.NetworkRules) > 0,
		"results.push": request.Results != nil && request.Results.Push != nil} {
		if there {
			return Made{}, refuse(run.NotOffered, "This is not offered here.", map[string]any{"member": member, "reason": "This version does not have it."})
		}
	}
	who, err := f.Who(ctx)
	if err != nil {
		return Made{}, err
	}
	out := Made{Name: nameOf(who, key), Creator: who, Request: runkey.DigestOfRequest(body)}
	spec, err := specOf(body)
	if err != nil {
		return Made{}, err
	}
	spec["createdBy"], spec["requestDigest"] = who, out.Request
	text, err := json.Marshal(map[string]any{"apiVersion": kind, "kind": "Run", "metadata": map[string]any{"name": out.Name}, "spec": spec})
	if err != nil {
		return Made{}, err
	}
	var made object
	err = f.ask(ctx, http.MethodPost, f.runs()+strict, text, &made)
	if errors.Is(err, errThere) {
		if made, err = f.get(ctx, out.Name); err != nil {
			return Made{}, err
		}
		// The name comes from who calls. Whoever took it before was somebody else, or meant something else.
		if made.Spec.CreatedBy != who || made.Spec.Request != out.Request {
			return Made{}, refuse(run.IdempotencyConflict, "The key was used for another content.", nil)
		}
		out.Replay = true
	}
	if err != nil {
		return Made{}, err
	}
	if made.Spec.CreatedBy != who || made.Spec.Request != out.Request || made.Metadata.UID == "" {
		return Made{}, errors.New("front: the API server keeps another run than the one that was sent; its kinds are of another version")
	}
	out.UID = made.Metadata.UID
	return out, nil
}

// Access lets the holder of a key use the run, for so many minutes. public is its SubjectPublicKeyInfo.
func (f Front) Access(ctx context.Context, made Made, public []byte, minutes int) error {
	if minutes < 1 || minutes > mostMinutes {
		return refuse(run.InvalidRequest, "An access holds for 1 minute to a day.", nil)
	}
	mark := make([]byte, 5)
	_, _ = rand.Read(mark)
	text, err := json.Marshal(map[string]any{"apiVersion": kind, "kind": "RunAccess",
		"metadata": map[string]any{"name": made.Name + "-" + hex.EncodeToString(mark)},
		"spec": map[string]any{"createdBy": made.Creator, "run": map[string]any{"name": made.Name, "uid": made.UID},
			"publicKey": base64.StdEncoding.EncodeToString(public), "role": "use", "validMinutes": minutes}})
	if err != nil {
		return err
	}
	return f.ask(ctx, http.MethodPost, f.path("runaccesses")+strict, text, nil)
}

// Find gives the id and the state of a run. Both are empty until the operator has seen it.
func (f Front) Find(ctx context.Context, made Made) (id string, state run.State, err error) {
	found, err := f.same(ctx, made)
	return found.Status.ID, found.Status.State, err
}

// Begun says whether [Front.Withdraw] refused because the run has a keeper by now, which stops it.
func Begun(err error) bool {
	var e *run.Error
	return errors.As(err, &e) && e.Code == run.WrongState
}

// ByID finds the object of a run by the id that the operator gave it, for a client that did not keep its name.
func (f Front) ByID(ctx context.Context, id string) (Made, run.State, error) {
	next := ""
	for range mostPages {
		var page struct {
			Metadata struct {
				Continue string `json:"continue"`
			} `json:"metadata"`
			Items []object `json:"items"`
		}
		ask := f.runs() + "?limit=100"
		if next != "" {
			ask += "&continue=" + url.QueryEscape(next)
		}
		if err := f.ask(ctx, http.MethodGet, ask, nil, &page); err != nil {
			return Made{}, "", err
		}
		for _, o := range page.Items {
			if o.Status.ID == id && id != "" && o.Metadata.UID != "" && nameForm.MatchString(o.Metadata.Name) {
				return Made{Name: o.Metadata.Name, UID: o.Metadata.UID, Creator: o.Spec.CreatedBy, Request: o.Spec.Request}, o.Status.State, nil
			}
		}
		if next = page.Metadata.Continue; next == "" {
			break
		}
	}
	return Made{}, "", refuse(run.RunNotFound, "There is no such run.", nil)
}

// mostPages bounds a list that another end makes as long as it likes.
const mostPages = 50

// same gives the object, unless another one has the name by now.
func (f Front) same(ctx context.Context, made Made) (object, error) {
	found, err := f.get(ctx, made.Name)
	if err == nil && found.Metadata.UID != made.UID {
		return object{}, refuse(run.RunNotFound, "There is no such run.", nil)
	}
	return found, err
}

// Withdraw stops a run that has no keeper yet: `spec.stop` is set, the operator ends the run as `stopped`, and the object
// stays, so that a repeat of its request finds it. A run that has begun is stopped by its keeper, which collects the
// result first.
//
// The object that changes is the one that was read: when the operator has written its state since, the API server refuses,
// and it is read again.
func (f Front) Withdraw(ctx context.Context, made Made) error {
	for i := 1; ; i++ {
		if err := f.withdraw(ctx, made); !errors.Is(err, errChanged) || i == withdrawals {
			return err
		}
	}
}

// withdrawals is how often a run is read again that changed in between.
const withdrawals = 5

// errChanged: the object is another one by now than the one that was read.
var errChanged = refuse(run.Unavailable, "The object changed at the same moment. Try once more.", nil)

func (f Front) withdraw(ctx context.Context, made Made) error {
	found, err := f.same(ctx, made)
	if err != nil {
		return err
	}
	if found.Metadata.ResourceVersion == "" {
		return errors.New("front: the API server gave a run without its version")
	}
	if found.Spec.Stop {
		return nil // somebody asked for it already
	}
	if s := found.Status.State; s != "" && !slices.Contains([]run.State{run.Preparing, run.Waiting}, s) {
		return refuse(run.WrongState, "The run has begun. Its keeper stops it.", map[string]any{"state": s})
	}
	text, err := json.Marshal(map[string]any{"metadata": map[string]any{"uid": made.UID, "resourceVersion": found.Metadata.ResourceVersion}, "spec": map[string]any{"stop": true}})
	if err != nil {
		return err
	}
	return f.ask(ctx, http.MethodPatch, f.runs()+"/"+made.Name+strict, text, nil)
}

// Place is what the status of the ClusterPolicy says.
type Place struct {
	Levels  []string `json:"levels"`
	MaxRuns int      `json:"maxRuns"`
	// Fingerprint is the one of the core's seal keys. A client pins it once, when a person confirms it, and compares it
	// from then on.
	Fingerprint string `json:"coreFingerprint"`
}

// Place reads what the cluster offers. There is one ClusterPolicy.
func (f Front) Place(ctx context.Context) (Place, error) {
	var list struct {
		Items []struct {
			Status Place `json:"status"`
		} `json:"items"`
	}
	if err := f.ask(ctx, http.MethodGet, policy, nil, &list); err != nil {
		return Place{}, err
	}
	if len(list.Items) != 1 {
		return Place{}, fmt.Errorf("front: the cluster has %d ClusterPolicies and not one", len(list.Items))
	}
	return list.Items[0].Status, nil
}

// strict: the API server refuses a member that the kind does not have. It would drop it otherwise, and a run would begin
// without a check that its request asks for.
const strict = "?fieldValidation=Strict"

func (f Front) path(what string) string { return group + "/namespaces/" + f.Namespace + "/" + what }
func (f Front) runs() string            { return f.path("runs") }

func (f Front) get(ctx context.Context, name string) (out object, err error) {
	return out, f.ask(ctx, http.MethodGet, f.runs()+"/"+name, nil, &out)
}

// errThere: an object with this name is there.
var errThere = errors.New("front: there is an object with this name")

const mostAnswer = 4 << 20

func (f Front) ask(ctx context.Context, method, path string, body []byte, into any) error {
	if !nameForm.MatchString(f.Namespace) {
		return refuse(run.InvalidRequest, "This is no namespace.", nil)
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	status, answer, err := f.API.Do(ctx, method, path, body)
	if err != nil {
		return fmt.Errorf("front: the API server did not answer: %w", err)
	}
	if len(answer) > mostAnswer {
		return errors.New("front: the answer of the API server is too long")
	}
	if status >= 200 && status < 300 {
		if into == nil {
			return nil
		}
		if err := json.Unmarshal(answer, into); err != nil {
			return errors.New("front: the answer of the API server cannot be read")
		}
		return nil
	}
	var why struct {
		Reason, Message string
	}
	_ = json.Unmarshal(answer, &why)
	details := map[string]any{"reason": why.Message}
	switch {
	case status == http.StatusConflict && why.Reason == "AlreadyExists":
		return errThere
	case status == http.StatusConflict:
		return errChanged
	case status == http.StatusUnauthorized:
		return refuse(run.InvalidAccess, "The cluster does not know the caller.", nil)
	case status == http.StatusForbidden:
		return refuse(run.Forbidden, "The cluster does not allow this to the caller.", details)
	case status == http.StatusNotFound:
		return refuse(run.RunNotFound, "The cluster has no such object, or does not have Aviary.", nil)
	case status == http.StatusUnprocessableEntity || status == http.StatusBadRequest:
		return refuse(run.InvalidRequest, "The cluster refused the content.", details)
	case status == http.StatusTooManyRequests:
		return refuse(run.RateLimited, "The cluster asks to wait.", nil)
	}
	return refuse(run.Unavailable, "The cluster could not do it.", map[string]any{"status": status})
}

// nameOf makes the name of a run from who calls and the key, so that two callers never meet and nobody reads the key in it.
func nameOf(who, key string) string {
	text, _ := json.Marshal([]string{who, key})
	sum := sha256.Sum256(text)
	return "r-" + hex.EncodeToString(sum[:20])
}

// specOf writes the request as the spec of a Run: the same members, with the names of Kubernetes. The keys of labels and
// settings are the caller's own and stay.
func specOf(body []byte) (map[string]any, error) {
	in := json.NewDecoder(bytes.NewReader(body))
	in.UseNumber()
	var value map[string]any
	if err := in.Decode(&value); err != nil {
		return nil, err
	}
	return renamed(value).(map[string]any), nil
}

func renamed(value any) any {
	switch v := value.(type) {
	case map[string]any:
		out := make(map[string]any, len(v))
		for name, inner := range v {
			if name != "labels" && name != "settings" {
				inner = renamed(inner)
			}
			out[camel(name)] = inner
		}
		return out
	case []any:
		for i := range v {
			v[i] = renamed(v[i])
		}
	}
	return value
}

func camel(name string) string {
	parts := strings.Split(name, "_")
	for i, part := range parts[1:] {
		if part != "" {
			parts[i+1] = strings.ToUpper(part[:1]) + part[1:]
		}
	}
	return strings.Join(parts, "")
}
