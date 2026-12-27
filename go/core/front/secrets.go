// The keys of a team for its runs: one Kubernetes Secret for one key and one host, written with the rights of the
// person at the client. The operator takes it from there.
//
// No error of these calls holds the value, or a word that the server sent: a server can quote what it refused.
package front

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"time"

	"github.com/iRavenIO/aviary/go/run"
)

const (
	// SecretValueKey is the one value of a Secret that Aviary makes.
	SecretValueKey = "value"
	// The label and the annotation that go/kinds/v1alpha1 names AllowLabel, AllowUse and HostsAnnotation: the Secret
	// allows the use, for these hosts.
	allowLabel, allowUse, hostsNote = "aviary.iraven.io/allow", "use", "aviary.iraven.io/hosts"
	// madeNote marks a Secret that this code made. The label alone does not say that: a person, or a store that writes
	// Secrets, sets it too.
	madeNote, madeBy = "aviary.iraven.io/made-by", "aviary-run"

	// A shorter value is easy to guess and would be masked in harmless text; the injector takes no longer one.
	leastValue, mostValue = 8, 16384
)

var (
	// secretForm is the form of a Secret's name that a Run takes, so it holds nothing that changes an address.
	secretForm = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$`)
	// hostForm is one exact name: no port, no `*`, no list.
	hostForm = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$`)
)

// ErrSecretThere: [Front.SetSecret] found a Secret with the name and left it as it was.
var ErrSecretThere = errors.New("front: a Secret with this name is there already, and it was left as it is")

// SecretName says whether this can be the name of a Secret.
func SecretName(name string) bool { return secretForm.MatchString(name) }

// SetSecret stores a key for requests to one host, in a new Secret. It writes over nothing.
func (f Front) SetSecret(ctx context.Context, name, host string, value []byte) error {
	if err := checkSecret(name, value); err != nil {
		return err
	}
	if !hostForm.MatchString(host) {
		return refuse(run.InvalidRequest, "A key is for one host: its full name in small letters, without a port or *.", nil)
	}
	// A POST, and never what `kubectl apply` does, which copies the value into an annotation.
	return f.secrets(ctx, http.MethodPost, "", map[string]any{"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
		"metadata": map[string]any{"name": name, "labels": map[string]string{allowLabel: allowUse},
			"annotations": map[string]string{hostsNote: host, madeNote: madeBy}},
		"data": map[string]string{SecretValueKey: base64.StdEncoding.EncodeToString(value)}}, nil)
}

// ReplaceSecret changes the value of a Secret that [Front.SetSecret] made, and nothing else of it. host is empty, or
// the one that the Secret has: a key does not move to another host.
func (f Front) ReplaceSecret(ctx context.Context, name, host string, value []byte) error {
	if err := checkSecret(name, value); err != nil {
		return err
	}
	found, err := f.ours(ctx, name)
	if err != nil {
		return err
	}
	if host != "" && found.Annotations[hostsNote] != host {
		return refuse(run.InvalidRequest, "The Secret is for another host, and a new value does not change that. Remove it and set it again.", nil)
	}
	// The uid and the version make sure that the object is the one that was looked at.
	return f.secrets(ctx, http.MethodPatch, name, map[string]any{
		"metadata": map[string]string{"uid": found.UID, "resourceVersion": found.ResourceVersion},
		"data":     map[string]string{SecretValueKey: base64.StdEncoding.EncodeToString(value)}}, nil)
}

// RemoveSecret deletes a Secret that [Front.SetSecret] made.
func (f Front) RemoveSecret(ctx context.Context, name string) error {
	if !SecretName(name) {
		return errName
	}
	found, err := f.ours(ctx, name)
	if err != nil {
		return err
	}
	return f.secrets(ctx, http.MethodDelete, name, map[string]any{"apiVersion": "v1", "kind": "DeleteOptions",
		"preconditions": map[string]string{"uid": found.UID, "resourceVersion": found.ResourceVersion}}, nil)
}

// The name is not repeated: somebody may have written the value in its place.
var errName = refuse(run.InvalidRequest, "The name of a secret has small letters, digits, - and points.", nil)

func checkSecret(name string, value []byte) error {
	if !SecretName(name) {
		return errName
	}
	printable := true
	for _, c := range value {
		printable = printable && c > ' ' && c < 0x7f
	}
	if len(value) < leastValue || len(value) > mostValue || !printable {
		return refuse(run.InvalidRequest, "A key has 8 to 16384 characters of ASCII, without spaces and ends of lines.", nil)
	}
	return nil
}

type secretMeta struct {
	UID             string            `json:"uid"`
	ResourceVersion string            `json:"resourceVersion"`
	Labels          map[string]string `json:"labels"`
	Annotations     map[string]string `json:"annotations"`
}

// ours reads what a Secret says about itself and refuses one that this code did not make.
func (f Front) ours(ctx context.Context, name string) (secretMeta, error) {
	var found struct {
		// The values are not decoded.
		Metadata secretMeta `json:"metadata"`
	}
	if err := f.secrets(ctx, http.MethodGet, name, nil, &found); err != nil {
		return secretMeta{}, err
	}
	m := found.Metadata
	if m.Labels[allowLabel] != allowUse || m.Annotations[madeNote] != madeBy || m.UID == "" || m.ResourceVersion == "" {
		return secretMeta{}, refuse(run.WrongState, "Aviary did not make this Secret, so it is left as it is.", nil)
	}
	return m, nil
}

// secrets is [Front.ask] for Secrets: nothing that the server or the way to it says goes into an error.
func (f Front) secrets(ctx context.Context, method, name string, body, into any) error {
	if !nameForm.MatchString(f.Namespace) {
		return refuse(run.InvalidRequest, "This is no namespace.", nil)
	}
	at := "/api/v1/namespaces/" + f.Namespace + "/secrets"
	if name != "" {
		at += "/" + name
	}
	var text []byte
	if body != nil {
		var err error
		if text, err = json.Marshal(body); err != nil {
			return errors.New("front: the Secret cannot be written")
		}
		defer clear(text)
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	status, answer, err := f.API.Do(ctx, method, at, text)
	// An answer holds the value.
	defer clear(answer)
	switch {
	case errors.Is(err, context.Canceled):
		return context.Canceled
	case err != nil || len(answer) > mostAnswer:
		// A broken answer is quoted by some errors, so none of it is passed on.
		return refuse(run.Unavailable, "The API server did not answer as it should. Whether it did what was asked is not known.", nil)
	case status >= 200 && status < 300:
		if into != nil && json.Unmarshal(answer, into) != nil {
			return errors.New("front: the answer of the API server cannot be read")
		}
		return nil
	}
	var why struct{ Reason string }
	_ = json.Unmarshal(answer, &why)
	switch {
	case status == http.StatusConflict && why.Reason == "AlreadyExists":
		return ErrSecretThere
	case status == http.StatusConflict:
		return errChanged
	case status == http.StatusUnauthorized:
		return refuse(run.InvalidAccess, "The cluster does not know the caller.", nil)
	case status == http.StatusForbidden:
		return refuse(run.Forbidden, "The cluster does not allow this to the caller on Secrets.", nil)
	case status == http.StatusNotFound:
		return refuse(run.InvalidRequest, "The cluster has no Secret with this name in this namespace.", nil)
	case status == http.StatusUnprocessableEntity || status == http.StatusBadRequest:
		return refuse(run.InvalidRequest, "The cluster refused the Secret. Its words are left out, since they can repeat the value.", nil)
	case status == http.StatusTooManyRequests:
		return refuse(run.RateLimited, "The cluster asks to wait.", nil)
	}
	return refuse(run.Unavailable, "The cluster could not do it.", map[string]any{"status": status})
}
