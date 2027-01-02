package keeper

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/iRavenIO/aviary/go/agentdef"
)

// Some agents read their sign-in from a file of their home and not from a variable. The box gets such a file with the placeholder of
// the run in the place of the token and with nothing of the person: no account, no plan and no token to renew with. The Mac puts
// the account into each call, beside the token. The Mac edition writes the same form (RunSignInFile.swift).

// placeholderEnds is 1 January 2100, so that the agent never tries to renew what is no token.
const placeholderEnds = 4_102_444_800

// placeholderAccount stands for the id of the account, which the Mac puts into each call.
const placeholderAccount = "aviary-placeholder-account"

type signInFile struct {
	path, variable string
}

// signInFileOf gives the file of a way to sign in, or nil.
func signInFileOf(way agentdef.DefinitionCredentialsItemChoicesItem) (*signInFile, error) {
	f := way.SignInFile
	if f == nil {
		return nil, nil
	}
	if f.Form != "openai-chatgpt-auth" {
		return nil, fmt.Errorf("keeper: a sign-in file of the form %s", f.Form)
	}
	return &signInFile{path: f.Path, variable: way.Env}, nil
}

func part(text string) string { return base64.RawURLEncoding.EncodeToString([]byte(text)) }

// tails says what the placeholder of a variable ends with. In a sign-in file it has the shape of a token that ends in 2100.
func (a *agent) tails() map[string]string {
	if a == nil || a.file == nil {
		return nil
	}
	return map[string]string{a.file.variable: "." + part(fmt.Sprintf(`{"exp":%d}`, placeholderEnds)) + "." + part("aviary-unsigned")}
}

// formFor is the form for the guest, with the sign-in file among the files of the agent's home.
func (a *agent) formFor(environment map[string]string) (string, error) {
	if a.file == nil {
		return a.form, nil
	}
	placeholder := environment[a.file.variable]
	if placeholder == "" {
		return "", errors.New("keeper: the sign-in file has no placeholder")
	}
	claims, err := json.Marshal(map[string]any{
		"exp": placeholderEnds, "https://api.openai.com/auth": map[string]any{"chatgpt_account_id": placeholderAccount},
	})
	if err != nil {
		return "", err
	}
	seed, err := json.Marshal(map[string]any{
		"auth_mode": "chatgpt", "OPENAI_API_KEY": nil, "last_refresh": time.Now().UTC().Format(time.RFC3339),
		"tokens": map[string]any{
			"access_token": placeholder, "refresh_token": "aviary-placeholder-no-refresh-token", "account_id": placeholderAccount,
			"id_token": part(`{"alg":"none","typ":"JWT"}`) + "." + part(string(claims)) + "." + part("aviary-unsigned"),
		},
	})
	if err != nil {
		return "", err
	}
	var form map[string]json.RawMessage
	if err := json.Unmarshal([]byte(a.form), &form); err != nil {
		return "", err
	}
	var home []agentdef.DefinitionHomeItem
	if form["home"] != nil {
		if err := json.Unmarshal(form["home"], &home); err != nil {
			return "", err
		}
	}
	home = append(home, agentdef.DefinitionHomeItem{Path: a.file.path, Join: agentdef.DefinitionHomeItemJoinJson, Seed: string(seed)})
	if form["home"], err = json.Marshal(home); err != nil {
		return "", err
	}
	out, err := json.Marshal(form)
	return string(out), err
}
