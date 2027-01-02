package main

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"os"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core/front"
	"github.com/iRavenIO/aviary/go/record"
)

const (
	mostPrompt = 1 << 20
	mostSecret = 64 << 10
)

// job is one command line of create: what is asked, and what is sent afterwards.
type job struct {
	request client.Request
	inputs  map[string]client.Input
	values  map[string][]byte
	file    *os.File
	// warnings has the names of the variables that look like keys.
	warnings []string
	line     *keeping          // nil: the run has no line to this machine
	model    *client.KeptModel // nil: no sign-in of this machine pays for the run
}

func (j *job) wipe() {
	for _, value := range j.values {
		clear(value)
	}
	if j.file != nil {
		_ = j.file.Close()
	}
}

func pairs(from list, what string) (map[string]string, error) {
	var out map[string]string
	for _, text := range from {
		name, value, ok := strings.Cut(text, "=")
		if !ok || name == "" {
			return nil, wrongf("--%s is a name, = and a value", what)
		}
		if out == nil {
			out = map[string]string{}
		}
		out[name] = value
	}
	return out, nil
}

// settingsOf reads what --set says.
func settingsOf(from list) (settings map[string]json.RawMessage, err error) {
	all, err := pairs(from, "set")
	if err != nil {
		return nil, err
	}
	for name, value := range all {
		if !json.Valid([]byte(value)) {
			return nil, wrongf("the value of --set %s is no JSON; a text stands in quotes", name)
		}
		if settings == nil {
			settings = map[string]json.RawMessage{}
		}
		settings[name] = json.RawMessage(value)
	}
	return settings, nil
}

func (o *options) job(args []string) (_ *job, err error) {
	j := &job{inputs: map[string]client.Input{}, values: map[string][]byte{}}
	defer func() {
		if err != nil {
			j.wipe()
		}
	}()
	r := &j.request
	r.PausedStatus = o.paused
	r.Title, r.Level, r.Image, r.Interaction, r.Life = o.title, o.level, o.image, "none", "task"
	if o.terminal {
		r.Interaction = "terminal"
		if o.agent != "" {
			r.Life = "session" // it ends when the agent does
		}
	}
	if r.Resumes = o.resumes; r.Resumes != "" && (o.agent == "" || o.files != "" || o.clone != "") {
		return nil, wrongf("--resumes goes with --agent, and without --files and --clone: the files come from the run before")
	}
	in := &client.Inputs{}
	switch {
	case o.agent != "" && len(args) == 0 && (o.prompt != "" || o.terminal) && o.cwd == "":
		r.Program = client.Program{Kind: "agent", Agent: o.agent}
		if o.prompt == "" {
			break // a person types it
		}
		text, err := small(o.prompt, mostPrompt)
		if err != nil {
			return nil, wrong{err}
		}
		if in.Prompt, err = j.text("prompt", "text", string(text)); err != nil {
			return nil, err
		}
	case o.agent == "" && len(args) > 0 && o.prompt == "":
		r.Program = client.Program{Kind: "command", Argv: args, CWD: o.cwd}
	default:
		return nil, wrongf("give a program after --, or --agent with --prompt-file, --terminal or both")
	}
	if r.Labels, err = pairs(o.labels, "label"); err != nil {
		return nil, err
	}
	if r.Settings, err = settingsOf(o.settings); err != nil {
		return nil, err
	}
	if len(o.env) > 0 {
		variables := map[string]string{}
		for _, text := range o.env {
			name, value, given := strings.Cut(text, "=")
			// A key in the place of a name is not repeated.
			shown := name
			if keyValue(name) {
				shown = "(a name that begins as a key does)"
			}
			if !given {
				if value, given = os.LookupEnv(name); !given {
					return nil, wrongf("--env %s: there is no such variable here", shown)
				}
			}
			if keyName(name) || keyValue(value) || keyValue(name) {
				j.warnings = append(j.warnings, shown)
			}
			variables[name] = value
		}
		if in.Environment, err = j.text("environment", "variables", variables); err != nil {
			return nil, err
		}
	}
	switch {
	case o.files != "" && o.clone != "", o.ref != "" && o.clone == "":
		return nil, wrongf("give --files, or --clone with or without --ref")
	case o.clone != "":
		in.Files = &client.Files{Kind: "git", URL: o.clone, Ref: o.ref}
	case o.files != "":
		if j.file, err = os.Open(o.files); err != nil {
			return nil, wrong{err}
		}
		size, digest, err := client.Measure(j.file)
		if err != nil {
			return nil, wrong{err}
		}
		in.Files = &client.Files{Kind: "archive", Bytes: size, Digest: digest}
		j.inputs["files"] = client.Input{Content: j.file, Bytes: size}
	}
	if *in != (client.Inputs{}) {
		r.Inputs = in
	}
	if len(o.outputs) > 0 {
		r.Results = &client.Results{Outputs: o.outputs}
	}
	for _, text := range o.secrets {
		if err := j.secret(text); err != nil {
			return nil, err
		}
	}
	if err := j.toGateway(); err != nil {
		return nil, err
	}
	if j.model != nil {
		if j.model.Agent = o.agent; o.agent == "" {
			return nil, wrongf("a sign-in of this machine goes with --agent")
		}
	}
	if j.line, err = o.wantsLine(j.model); err != nil {
		return nil, err
	}
	if j.line != nil {
		r.Line = &j.line.asked
		if j.line.folder != nil {
			const mode = "run.filesystem.mode"
			if value, set := r.Settings[mode]; set && string(value) != `"direct"` {
				return nil, wrongf("--live is the value direct of %s", mode)
			}
			if r.Settings == nil {
				r.Settings = map[string]json.RawMessage{}
			}
			r.Settings[mode] = json.RawMessage(`"direct"`)
		}
	}
	return j, nil
}

// keyName and keyValue say whether a variable looks like a key. No such list is complete, so this only warns.
func keyName(name string) bool {
	name = strings.ToUpper(name)
	return slices.ContainsFunc([]string{"KEY", "TOKEN", "SECRET", "PASSWORD"}, func(part string) bool { return strings.Contains(name, part) })
}

func keyValue(value string) bool {
	return slices.ContainsFunc([]string{"sk-", "ghp_", "github_pat_", "AKIA", "xoxb-"}, func(start string) bool { return strings.HasPrefix(value, start) })
}

// text makes a text input. The nonce keeps the digest, which stands in the log, from telling a text that can be guessed.
func (j *job) text(name, member string, value any) (*client.Text, error) {
	nonce := make([]byte, 32)
	_, _ = rand.Read(nonce) // it never fails
	data, err := json.Marshal(map[string]any{"nonce": nonce, member: value})
	if err != nil {
		return nil, err
	}
	j.inputs[name] = client.Input{Content: bytes.NewReader(data), Bytes: int64(len(data))}
	return &client.Text{Bytes: int64(len(data)), Digest: client.Digest(data)}, nil
}

// toGateway names the host of the model gateway in the secret that signs in there. The value is sealed to it, so it goes to no other
// host, whatever the cluster says.
func (j *job) toGateway() error {
	given, ok := j.request.Settings["run.agent.modelGateway.address"]
	if !ok {
		return nil
	}
	var address string
	if json.Unmarshal(given, &address) != nil {
		return wrongf("the address of the model gateway is a text")
	}
	u, err := url.Parse(address)
	if err != nil || u.Hostname() == "" {
		return wrongf("the address of the model gateway is no address with https")
	}
	for i := range j.request.Secrets {
		if use := &j.request.Secrets[i].Use; use.Slot != "" {
			use.Hosts = []string{strings.ToLower(u.Hostname())}
		}
	}
	return nil
}

func (j *job) secret(what string) error {
	var s client.Secret
	var env, file, from string
	one := map[string]*string{"name": &s.Name, "slot": &s.Use.Slot, "choice": &s.Use.Choice, "header": &s.Use.Header,
		"format": &s.Use.Format, "variable": &s.Use.Variable, "env": &env, "file": &file, "from": &from}
	for _, text := range strings.Split(what, ",") {
		name, value, _ := strings.Cut(text, "=")
		at, known := one[name]
		switch {
		case value == "" || !known && name != "host":
			// The text is not repeated: somebody may have written the value there.
			return wrongf("--secret takes name=, host=, header=, format=, variable=, slot=, choice=, env=, file= and from=, with commas between")
		case name == "host":
			s.Use.Hosts = append(s.Use.Hosts, value)
		case *at != "":
			return wrongf("--secret has %s= twice", name)
		default:
			*at = value
		}
	}
	slot := s.Use.Slot != "" && s.Use.Choice != "" && s.Use.Hosts == nil && s.Use.Header+s.Use.Format+s.Use.Variable == ""
	header := len(s.Use.Hosts) > 0 && s.Use.Header != "" && s.Use.Slot+s.Use.Choice == ""
	places := 0
	for _, place := range []string{env, file, from} {
		if place != "" {
			places++
		}
	}
	onMac := slot && places == 0
	if s.Name == "" || slot == header || places != 1 && !onMac || from != "" && !header {
		return wrongf("--secret needs name=, then host= and header= or slot= and choice=, then env= or file=; from= goes with host= and header=. " +
			"A sign-in of this machine has slot= and choice= alone")
	}
	if slices.ContainsFunc(j.request.Secrets, func(other client.Secret) bool { return other.Name == s.Name }) {
		return wrongf("two secrets have the name %s", s.Name)
	}
	if onMac {
		if j.model != nil {
			return wrongf("a run has one sign-in of this machine")
		}
		j.model = &client.KeptModel{Slot: s.Use.Slot, Choice: s.Use.Choice}
		j.request.Secrets = append(j.request.Secrets, s)
		return nil
	}
	if from != "" {
		if !front.SecretName(from) {
			return wrongf("from= is the name of a secret: small letters, digits, - and points")
		}
		if _, after, found := strings.Cut(s.Use.Format, "{secret}"); len(s.Use.Hosts) != 1 || s.Use.Variable == "" ||
			s.Use.Format != "" && (!found || after != "") {
			return wrongf("with from=, --secret needs one host=, a variable=, and a format= that ends with {secret}")
		}
		s.Source = &client.SecretSource{KubernetesSecret: client.KubernetesSecretKey{Name: from, Key: front.SecretValueKey}}
		j.request.Secrets = append(j.request.Secrets, s)
		return nil
	}
	var value []byte
	if env != "" {
		value = []byte(os.Getenv(env))
	} else {
		var err error
		if value, err = small(file, mostSecret); err != nil {
			return wrong{err}
		}
	}
	// A file mostly ends with a line feed that is not a part of the value.
	value = bytes.TrimSuffix(bytes.TrimSuffix(value, []byte("\n")), []byte("\r"))
	if len(value) == 0 {
		return wrongf("the secret %s is empty", s.Name)
	}
	j.values[s.Name] = value
	j.request.Secrets = append(j.request.Secrets, s)
	return nil
}

func small(path string, most int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	data, err := io.ReadAll(io.LimitReader(f, most+1))
	if err == nil && int64(len(data)) > most {
		err = fmt.Errorf("%s has more than %d bytes", record.Quote(path), most)
	}
	return data, err
}
