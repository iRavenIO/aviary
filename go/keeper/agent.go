package keeper

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/agentdef"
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
	a := &agent{definition: d, form: string(form), hookSets: filepath.Join(filepath.Dir(filepath.Clean(folder)), "hook-sets")}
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
// not the request says where such a secret goes.
func (a *agent) signIn(asked []run.SecretRequest) ([]run.SecretRequest, error) {
	out := slices.Clone(asked)
	for i, s := range out {
		if s.Use.Slot == "" && s.Use.Choice == "" {
			continue
		}
		if a == nil {
			return nil, refused("secrets", "A command has no slot. Name a host and a header.")
		}
		slot, way, ok := a.definition.Way(s.Use.Slot, s.Use.Choice)
		switch {
		case !ok:
			return nil, refused("secrets", "The agent has no such way to sign in.")
		case s.Source != nil:
			return nil, refused("secrets", "A slot takes a sealed value. A Kubernetes Secret needs a host and a header.")
		case way.Setup.HostKeychain != "" || way.Setup.HostFile != "":
			return nil, refused("secrets", "This way to sign in needs the Mac, and the run has no line to one.")
		case a.choices.SignIn != "":
			return nil, refused("secrets", "An agent signs in once.")
		}
		a.choices.SignIn = way.ID
		out[i].Use = run.SecretUse{Hosts: slot.Hosts, Header: strings.ToLower(way.Header), Format: way.Format, Variable: way.Env}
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
