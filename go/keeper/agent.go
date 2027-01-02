package keeper

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/agentdef"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/policy"
	"github.com/iRavenIO/aviary/go/run"
)

// The settings of an agent that this keeper carries out.
const (
	keyAgentHooks     = "run.agent.hookSet"
	keyAgentFold      = "run.agent.fold"
	keyAgentSubagents = "run.agent.subagents"
	keyAgentServers   = "run.agent.mcp.allow"
	keyAgentModel     = "run.agent.model"
	keyAgentEffort    = "run.agent.effort"
	keyAgentArgs      = "run.agent.args"
	keyAgentSignIn    = "run.agent.signIn"
	keyAgentSkip      = "run.agent.skipPermissions"
	keyAgentImport    = "run.agent.importSettings"
	keyAgentGateway   = "run.agent.modelGateway.address"
	keyAgentCeiling   = "run.agent.modelGateway.ceiling"
)

const (
	terminalName = "xterm-256color"
	// maxAgentPrompt is less than the contract allows: the prompt is an argument, and Linux takes no longer one.
	maxAgentPrompt = 64 << 10
)

var agentID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,63}$`)

// agent is the coding agent of a run. nil: the run has a plain command.
type agent struct {
	definition *agentdef.Definition
	form       string
	choices    agentdef.Choices // without the prompt and the environment
	prompted   bool
	hookSets   string // the folder of the hook sets, beside that of the definitions
	governed   governed
	builtIn    string      // the file of the built-in rules, beside them
	rules      []pod.Rule  // those of its sign-in
	run        string      // the id of the run, for the model gateway
	file       *signInFile // the file of the agent's home that holds its placeholder, or nil
}

// agentOf reads the definition of the run's agent in folder.
func agentOf(r run.Request, folder string) (*agent, error) {
	if r.Program.Kind != run.KindAgent {
		return nil, nil
	}
	none := refused("program.agent", "This place does not have this agent.")
	if folder == "" || !agentID.MatchString(r.Program.Agent) {
		return nil, none
	}
	data, err := os.ReadFile(filepath.Join(folder, r.Program.Agent+".json"))
	if errors.Is(err, os.ErrNotExist) {
		return nil, none
	}
	if err != nil {
		return nil, err
	}
	d, err := agentdef.Read(data)
	if err != nil {
		return nil, err
	}
	if d.ID != r.Program.Agent {
		return nil, fmt.Errorf("keeper: the definition of %s has another name", r.Program.Agent)
	}
	form, err := d.Form()
	if err != nil {
		return nil, err
	}
	if len(form) > link.MaxForm {
		return nil, errors.New("keeper: the definition of the agent is too long")
	}
	a := &agent{definition: d, form: string(form)}
	beside := filepath.Dir(filepath.Clean(folder))
	a.hookSets, a.builtIn = filepath.Join(beside, "hook-sets"), filepath.Join(beside, "built-in-rules", "rules.json")
	a.choices.Alone = r.Interaction == run.InteractionNone
	if !a.choices.Alone {
		a.choices.Terminal = terminalName
	}
	if in := r.Inputs; in != nil && in.Prompt != nil {
		if in.Prompt.Bytes > maxAgentPrompt {
			return nil, refused("inputs.prompt", "The prompt of an agent has at most 65536 bytes here.")
		}
		a.prompted = true
	}
	return a, nil
}

// signIn puts the host, the header and the variable of the agent's definition in the place of a slot. The definition and
// not the request says where such a secret goes. A way that reads the sign-in of a Mac needs the line of the run: the Mac makes those
// calls, and the value never comes here.
func (a *agent) signIn(asked []run.SecretRequest, mac *run.LineRequest, set map[string]any) ([]run.SecretRequest, error) {
	out := slices.Clone(asked)
	for i, s := range out {
		if s.Use.Slot == "" && s.Use.Choice == "" {
			continue
		}
		if a == nil {
			return nil, refused("secrets", "A command has no slot. Name a host and a header.")
		}
		slot, way, ok := a.definition.Way(s.Use.Slot, s.Use.Choice)
		onMac := way.Setup.HostKeychain != "" || way.Setup.HostFile != ""
		switch {
		case !ok:
			return nil, refused("secrets", "The agent has no such way to sign in.")
		case s.Source != nil:
			return nil, refused("secrets", "A slot takes a sealed value. A Kubernetes Secret needs a host and a header.")
		case onMac && (mac == nil || !slices.Contains(mac.Channels, string(line.Model))):
			return nil, refused("secrets", "This way to sign in needs the Mac, and the run has no line to one for the calls to the model.")
		case a.choices.SignIn != "":
			return nil, refused("secrets", "An agent signs in once.")
		}
		rules, err := modelRules(a.builtIn, slot)
		if err != nil {
			return nil, err
		}
		if way.ModelGateway != nil {
			// Who gives the key names the address in the same request: a key goes to no host that its owner did not name.
			address, _ := set[keyAgentGateway].(string)
			if rules, err = a.through(address, rules); err != nil {
				return nil, err
			}
			a.choices.Gateway, slot.Hosts = address, []string{rules[0].Host}
			// The injector opens the value only for the host that the client sealed it to, and it does not ask the keeper which.
			if !slices.Equal(s.Use.Hosts, slot.Hosts) {
				return nil, refused("secrets", "A key of a model gateway names the host of its address, "+rules[0].Host+", and no other.")
			}
		} else if len(s.Use.Hosts) > 0 {
			return nil, refused("secrets", "The definition of the agent says to which host this way to sign in goes. Name no host.")
		}
		if a.file, err = signInFileOf(filepath.Join(filepath.Dir(a.builtIn), "sign-in-files.json"), way); err != nil {
			return nil, err
		}
		a.choices.SignIn, a.rules = way.ID, rules
		out[i].OnMac = onMac
		out[i].Use = run.SecretUse{Hosts: slot.Hosts, Header: strings.ToLower(way.Header), Format: way.Format, Variable: way.Env}
	}
	return out, nil
}

// reach adds the rules of the agent's sign-in to those of the run, as on a Mac: whoever starts an agent with its key wants it to
// reach its model. They are the built-in rules of the app, so each request is also held against the form that the model's own
// tools for the web do not fit. The rules of the run stay beside them. What a policy forbids is not added.
func (a *agent) reach(settings map[string]any, p *policy.Policy) error {
	if a == nil {
		return nil
	}
	if err := a.gatewayOnly(settings); err != nil {
		return err
	}
	if len(a.rules) == 0 || settings[keyMode] != pod.ModeAllowlist {
		return nil
	}
	for _, r := range a.rules {
		if p.MayAddRule(r.Host) != nil {
			return forbidden(p, keyAllow, "The agent needs the host "+r.Host+" for its model, and a policy does not allow it.")
		}
	}
	asked, _ := settings[keyAllow].([]pod.Rule)
	for _, r := range asked {
		if slices.ContainsFunc(a.rules, func(own pod.Rule) bool { return own.ID == r.ID }) {
			return notHere(keyAllow, "the agent has a rule with the id "+r.ID+" of its own")
		}
	}
	settings[keyAllow] = append(slices.Clone(a.rules), asked...)
	return nil
}

// modelRules reads the built-in rules for a slot. One whose definition names no form of requests gets a plain rule for each
// of its hosts.
func modelRules(file string, slot agentdef.DefinitionCredentialsItem) ([]pod.Rule, error) {
	if slot.Schema == "" {
		var out []pod.Rule
		for i, host := range slot.Hosts {
			out = append(out, pod.Rule{ID: fmt.Sprint("model-", i+1), Protocol: "http", Host: host, Port: 443, MaxRequestBytes: ruleBytes})
		}
		return out, nil
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	var table map[string][]struct {
		pod.Rule
		Decoder string `json:"decoder"`
	}
	if err := json.Unmarshal(data, &table); err != nil {
		return nil, fmt.Errorf("keeper: the built-in rules: %w", err)
	}
	var out []pod.Rule
	for _, r := range table[slot.Schema] {
		if !slices.Contains(slot.Hosts, r.Host) {
			return nil, errors.New("keeper: a built-in rule is for a host that the sign-in does not name")
		}
		r.Credential = "" // the name of the secret comes with the secret
		out = append(out, r.Rule)
	}
	if len(out) == 0 {
		return nil, errors.New("keeper: there is no built-in rule for the requests of this agent")
	}
	return out, nil
}

// take reads the settings that came out of the fold. A choice that the agent cannot take ends the run before its start.
func (a *agent) take(settings map[string]any, p *policy.Policy) error {
	c := a.choices
	c.Model, _ = settings[keyAgentModel].(string)
	c.Effort, _ = settings[keyAgentEffort].(string)
	if id, named := settings[keyAgentSignIn].(string); named {
		if c.SignIn != "" && c.SignIn != id {
			return refused("settings", keyAgentSignIn+": the run signs in another way.")
		}
		c.SignIn = id
	}
	c.Args, _ = settings[keyAgentArgs].([]string)
	c.SkipPermissions, _ = settings[keyAgentSkip].(bool)
	trial := c
	if a.prompted {
		trial.Prompt = "a prompt"
	}
	if _, err := a.definition.Start(trial); err != nil {
		return &run.Error{Code: run.NotOffered, Message: "The agent cannot start like this.", Details: map[string]any{"member": "settings", "reason": short(err.Error())}}
	}
	g, err := a.govern(settings, c.SkipPermissions, p)
	if err != nil {
		return err
	}
	a.choices, a.governed = c, g
	if _, err := a.rootFiles(DefaultDir); err != nil { // what is too long fails here, where the answer can say so
		return notHere("run.agent", short(err.Error()))
	}
	return nil
}

// start is what the machine is told.
func (a *agent) start(prompt string, environment map[string]string) (agentdef.Start, error) {
	c := a.choices
	c.Prompt, c.Environment = prompt, environment
	return a.definition.Start(c)
}
