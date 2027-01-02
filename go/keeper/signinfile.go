package keeper

import (
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/iRavenIO/aviary/go/agentdef"
)

// Some agents read their sign-in from a file of their home and not from a variable. The box gets such a file with the placeholder of
// the run in the place of the token and with nothing of the person: no account, no plan and no token to renew with. The Mac puts
// the account into each call, beside the token. The Mac edition writes the same form (RunSignInFile.swift).

type signInFile struct {
	path, variable string
	form           agentdef.SignInFile
}

// signInFileOf gives the file of a way to sign in, or nil.
func signInFileOf(forms string, way agentdef.DefinitionCredentialsItemChoicesItem) (*signInFile, error) {
	f := way.SignInFile
	if f == nil {
		return nil, nil
	}
	form, err := agentdef.ReadSignInFile(forms, string(f.Form))
	if err != nil {
		return nil, fmt.Errorf("keeper: %w", err)
	}
	return &signInFile{path: f.Path, variable: way.Env, form: form}, nil
}

// tails says what the placeholder of a variable ends with. In a sign-in file it has the shape of a token that ends in 2100.
func (a *agent) tails() map[string]string {
	if a == nil || a.file == nil {
		return nil
	}
	return map[string]string{a.file.variable: agentdef.SignInTail()}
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
	seed, err := a.file.form.With(placeholder, time.Now())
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
	home = append(home, agentdef.DefinitionHomeItem{Path: a.file.path, Join: agentdef.DefinitionHomeItemJoinJson, Seed: seed})
	if form["home"], err = json.Marshal(home); err != nil {
		return "", err
	}
	out, err := json.Marshal(form)
	return string(out), err
}
