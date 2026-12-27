package front

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
)

const given = "stand-in-value-0123456789"

// shelf is an API server with the Secrets of one namespace. It quotes what it was sent when it refuses.
type shelf struct {
	secrets map[string]map[string]any
	calls   []string
	fail    int
	broken  error
}

func (s *shelf) Do(_ context.Context, method, path string, body []byte) (int, []byte, error) {
	s.calls = append(s.calls, method+" "+path)
	quoted := "you sent " + string(body) + " that is " + given + " " + base64.StdEncoding.EncodeToString([]byte(given))
	if s.broken != nil {
		return 0, nil, fmt.Errorf("malformed answer %q: %w", quoted, s.broken)
	}
	no := func(status int, reason string) (int, []byte, error) {
		text, _ := json.Marshal(map[string]string{"reason": reason, "message": quoted})
		return status, text, nil
	}
	if s.fail != 0 {
		return no(s.fail, "X")
	}
	var in map[string]any
	_ = json.Unmarshal(body, &in)
	const all = "/api/v1/namespaces/team/secrets"
	if method == http.MethodPost && strings.HasPrefix(path, all) {
		name, _ := in["metadata"].(map[string]any)["name"].(string)
		if s.secrets[name] != nil {
			return no(http.StatusConflict, "AlreadyExists")
		}
		meta := in["metadata"].(map[string]any)
		meta["uid"], meta["resourceVersion"] = "u-"+name, "1"
		s.secrets[name] = in
		text, _ := json.Marshal(in)
		return http.StatusCreated, text, nil
	}
	name := strings.TrimPrefix(path, all+"/")
	found := s.secrets[name]
	if found == nil {
		return no(http.StatusNotFound, "NotFound")
	}
	switch method {
	case http.MethodPatch:
		for key, value := range in["data"].(map[string]any) {
			found["data"].(map[string]any)[key] = value
		}
	case http.MethodDelete:
		if in["preconditions"].(map[string]any)["uid"] != "u-"+name {
			return no(http.StatusConflict, "Conflict")
		}
		delete(s.secrets, name)
	}
	text, _ := json.Marshal(found)
	return http.StatusOK, text, nil
}

// clean fails when an error, in any printed form, holds the value or what the server said.
func clean(t *testing.T, err error) {
	t.Helper()
	if err == nil {
		t.Error("it was not refused")
		return
	}
	details, _ := json.Marshal(err)
	for _, text := range []string{err.Error(), fmt.Sprintf("%+v", err), fmt.Sprintf("%#v", err), string(details)} {
		for _, never := range []string{given, base64.StdEncoding.EncodeToString([]byte(given)), "you sent"} {
			if strings.Contains(text, never) {
				t.Errorf("the error holds %q: %s", never, text)
			}
		}
	}
}

func shelved() (*shelf, Front) {
	s := &shelf{secrets: map[string]map[string]any{}}
	return s, Front{API: s, Namespace: "team"}
}

func TestASecretIsSetReplacedAndRemoved(t *testing.T) {
	s, f := shelved()
	if err := f.SetSecret(t.Context(), "anthropic", "api.anthropic.com", []byte(given)); err != nil {
		t.Fatal(err)
	}
	text, _ := json.Marshal(s.secrets["anthropic"])
	for _, want := range []string{`"aviary.iraven.io/allow":"use"`, `"aviary.iraven.io/hosts":"api.anthropic.com"`,
		`"aviary.iraven.io/made-by":"aviary-run"`, `"value":"` + base64.StdEncoding.EncodeToString([]byte(given)) + `"`} {
		if !strings.Contains(string(text), want) {
			t.Error(want, "is not in", string(text))
		}
	}
	if strings.Contains(string(text), "last-applied") || len(s.calls) != 1 || !strings.HasPrefix(s.calls[0], "POST ") {
		t.Error("it is created by one POST:", s.calls)
	}
	if err := f.ReplaceSecret(t.Context(), "anthropic", "", []byte("another-value")); err != nil {
		t.Fatal(err)
	}
	if s.secrets["anthropic"]["data"].(map[string]any)["value"] != base64.StdEncoding.EncodeToString([]byte("another-value")) {
		t.Error("the value is the old one")
	}
	if err := f.RemoveSecret(t.Context(), "anthropic"); err != nil || len(s.secrets) != 0 {
		t.Error(err, s.secrets)
	}
}

// A Secret that Aviary did not make is not written over and not removed, also when somebody gave it our label.
func TestASecretOfSomebodyElse(t *testing.T) {
	for name, meta := range map[string]string{
		"nothing":   `{}`,
		"our label": `{"labels":{"aviary.iraven.io/allow":"use"},"annotations":{"aviary.iraven.io/hosts":"a.example.com"}}`,
		"our mark":  `{"annotations":{"aviary.iraven.io/made-by":"aviary-run"}}`,
	} {
		s, f := shelved()
		var m map[string]any
		_ = json.Unmarshal([]byte(meta), &m)
		m["uid"], m["resourceVersion"] = "u-s", "1"
		s.secrets["s"] = map[string]any{"metadata": m, "data": map[string]any{"value": "b2xk"}}
		err := f.SetSecret(t.Context(), "s", "a.example.com", []byte(given))
		if !errors.Is(err, ErrSecretThere) {
			t.Error(name, err)
		}
		clean(t, err)
		for _, err := range []error{f.ReplaceSecret(t.Context(), "s", "", []byte(given)), f.RemoveSecret(t.Context(), "s")} {
			clean(t, err)
			// A code alone would make this one and the Secret that is there the same error.
			if errors.Is(err, ErrSecretThere) {
				t.Error(name, err)
			}
		}
		if s.secrets["s"] == nil || s.secrets["s"]["data"].(map[string]any)["value"] != "b2xk" {
			t.Error(name, "was changed")
		}
		for _, call := range s.calls {
			if strings.HasPrefix(call, "PATCH") || strings.HasPrefix(call, "DELETE") {
				t.Error(name, call)
			}
		}
	}
}

func TestAReplaceForAnotherHost(t *testing.T) {
	s, f := shelved()
	if err := f.SetSecret(t.Context(), "s", "a.example.com", []byte(given)); err != nil {
		t.Fatal(err)
	}
	clean(t, f.ReplaceSecret(t.Context(), "s", "b.example.com", []byte("another-value")))
	if len(s.calls) != 2 {
		t.Error("it was written:", s.calls)
	}
}

func TestAServerThatQuotesTheValue(t *testing.T) {
	for _, status := range []int{400, 401, 403, 404, 409, 422, 429, 500} {
		s, f := shelved()
		s.fail = status
		clean(t, f.SetSecret(t.Context(), "s", "a.example.com", []byte(given)))
		clean(t, f.ReplaceSecret(t.Context(), "s", "", []byte(given)))
		clean(t, f.RemoveSecret(t.Context(), "s"))
	}
	s, f := shelved()
	s.broken = errors.New("broken")
	clean(t, f.SetSecret(t.Context(), "s", "a.example.com", []byte(given)))
	clean(t, f.ReplaceSecret(t.Context(), "s", "", []byte(given)))
	clean(t, f.RemoveSecret(t.Context(), "s"))
	s.broken = context.Canceled
	if err := f.RemoveSecret(t.Context(), "s"); !errors.Is(err, context.Canceled) {
		t.Error(err)
	}
}

func TestWhatIsNoSecret(t *testing.T) {
	s, f := shelved()
	for name, value := range map[string]string{"short": "1234567", "long": strings.Repeat("a", 16385), "a space": "abcd efgh",
		"a line end": "abcdefgh\n", "not ASCII": "abcdefgh\u00e9", "a zero": "abcdefgh\x00", "empty": ""} {
		if err := f.SetSecret(t.Context(), "s", "a.example.com", []byte(value)); err == nil || value != "" && strings.Contains(err.Error(), value) {
			t.Error(name, err)
		}
		if err := f.ReplaceSecret(t.Context(), "s", "", []byte(value)); err == nil {
			t.Error(name, "replaced")
		}
	}
	for _, host := range []string{"", "*", "*.example.com", "a.example.com:443", "a.example.com,b.example.com", "A.example.com", "https://a.example.com", given + " "} {
		if err := f.SetSecret(t.Context(), "s", host, []byte(given)); err == nil || strings.Contains(err.Error(), given) {
			t.Error("host", host, err)
		}
	}
	for _, name := range []string{"", "../configmaps/x", "a/b", "a?b", "Sk-" + given} {
		for _, err := range []error{f.SetSecret(t.Context(), name, "a.example.com", []byte(given)), f.RemoveSecret(t.Context(), name)} {
			if err == nil || strings.Contains(err.Error(), given) {
				t.Error("name", name, err)
			}
		}
	}
	if len(s.calls) != 0 {
		t.Error("something was sent:", s.calls)
	}
	for _, size := range []int{8, 16384} {
		if err := f.SetSecret(t.Context(), fmt.Sprintf("s%d", size), "a.example.com", []byte(strings.Repeat("a", size))); err != nil {
			t.Error(size, err)
		}
	}
}
