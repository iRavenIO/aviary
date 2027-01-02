package agentdef

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"
)

// SignInFile is the form of a file in which an agent keeps its sign-in, as sign-in-files.json has it beside the rules of the calls.
// The agent finds a placeholder in it in the place of the token, and nothing of the person.
type SignInFile struct {
	// AccountHeader is the field of a call that names the account of the person.
	AccountHeader string `json:"accountHeader"`
	// Claims is the content of {identity}, and File the file. {token} is the placeholder and {now} the time.
	Claims json.RawMessage `json:"claims"`
	File   json.RawMessage `json:"file"`
}

// ReadSignInFile finds the form with this name in sign-in-files.json.
func ReadSignInFile(path, form string) (SignInFile, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return SignInFile{}, err
	}
	var all map[string]SignInFile
	if err := json.Unmarshal(data, &all); err != nil {
		return SignInFile{}, fmt.Errorf("the forms of the sign-in files: %w", err)
	}
	f, ok := all[form]
	if !ok || f.AccountHeader == "" || len(f.Claims) == 0 || len(f.File) == 0 {
		return SignInFile{}, fmt.Errorf("there is no sign-in file of the form %s", form)
	}
	return f, nil
}

// signInEnds is 1 January 2100, so that the agent never tries to renew what is no token.
const signInEnds = 4_102_444_800

func part(text string) string { return base64.RawURLEncoding.EncodeToString([]byte(text)) }

// SignInTail is what a placeholder in such a file ends with: with it, it has the shape of a token that ends in 2100.
func SignInTail() string {
	return "." + part(fmt.Sprintf(`{"exp":%d}`, signInEnds)) + "." + part("aviary-unsigned")
}

// With gives the file with this placeholder.
func (f SignInFile) With(placeholder string, now time.Time) (string, error) {
	var claims, file any
	if err := errors.Join(json.Unmarshal(f.Claims, &claims), json.Unmarshal(f.File, &file)); err != nil {
		return "", err
	}
	text, err := json.Marshal(claims)
	if err != nil {
		return "", err
	}
	whole, err := json.Marshal(file)
	if err != nil {
		return "", err
	}
	quoted, err := json.Marshal(placeholder)
	if err != nil {
		return "", err
	}
	return strings.NewReplacer(`"{token}"`, string(quoted), `"{now}"`, `"`+now.UTC().Format(time.RFC3339)+`"`,
		`"{identity}"`, `"`+part(`{"alg":"none","typ":"JWT"}`)+"."+part(string(text))+"."+part("aviary-unsigned")+`"`).Replace(string(whole)), nil
}
