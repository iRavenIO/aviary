package agentdef

import (
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"regexp"
	"slices"
	"strings"
)

// The guests that a definition names.
const (
	GuestLinux = DefinitionGuestsItem("linux")
	maxPrompt  = 64 << 10
)

// Choices are what a run sets for its agent.
type Choices struct {
	// Alone starts the agent for one task with nobody there, as `launch.headless` says. It needs a Prompt.
	Alone  bool
	Prompt string
	// SkipPermissions starts the agent without its own questions.
	SkipPermissions bool
	Model, Effort   string
	// SignIn is the id of a way to sign in. Its arguments come right after those of the agent. Empty: none.
	SignIn string
	// Gateway is the address of the model gateway that SignIn has a key for. Only a way with `modelGateway` takes one, and needs one.
	Gateway string
	// Session is the id of the session to go on with. Its arguments come right before the prompt. Empty: a new one.
	Session string
	// Args come after all the others, before the prompt.
	Args []string
	// Environment is that of the run. It wins over the variables of the definition.
	Environment map[string]string
	// Terminal is the value of TERM. Empty: the run has no terminal.
	Terminal string
}

// Start is how the agent is started.
type Start struct {
	Argv        []string
	Environment map[string]string
}

var (
	plainValue = regexp.MustCompile(`^[A-Za-z0-9._\[\]][A-Za-z0-9._\[\]-]{0,63}$`)
	effortPair = regexp.MustCompile(`^[a-z][a-z0-9_.]*=\{effort\}$`)
)

// Start gives the command and the environment of a run of the agent, in the order in which the Mac's daemon puts them.
// A choice that the agent cannot take is an error, and is never left out in silence.
func (d *Definition) Start(c Choices) (Start, error) {
	no := func(format string, a ...any) (Start, error) {
		return Start{}, fmt.Errorf("agentdef: "+d.ID+": "+format, a...)
	}
	l := d.Launch
	if l == nil || len(l.Argv) == 0 || !slices.Contains(d.Guests, GuestLinux) {
		return no("it does not start on Linux")
	}
	argv, skip := l.Argv, l.SkipPermissionsArgs
	if c.Alone {
		if l.Headless == nil || len(l.Headless.Argv) == 0 {
			return no("it takes no task with nobody there")
		}
		if c.Prompt == "" {
			return no("a task needs a prompt")
		}
		argv = l.Headless.Argv
		if l.Headless.SkipPermissionsArgs != nil {
			skip = l.Headless.SkipPermissionsArgs
		}
	}
	argv = slices.Clone(argv)
	variable := "" // takes the address of a model gateway
	if c.SignIn != "" {
		way, ok := d.SignIn(c.SignIn)
		if !ok {
			return no("it has no such way to sign in")
		}
		if (way.ModelGateway != nil) != (c.Gateway != "") {
			return no("a way to sign in at a model gateway needs its address, and no other takes one")
		}
		for _, one := range way.LaunchArgs {
			argv = append(argv, strings.ReplaceAll(one, "{gateway}", c.Gateway))
		}
		if way.ModelGateway != nil && way.ModelGateway.Variable != "" {
			variable = way.ModelGateway.Variable
		}
	}
	if c.SkipPermissions {
		if len(skip) == 0 {
			return no("it always asks for permissions")
		}
		argv = append(argv, skip...)
	}
	if c.Model != "" {
		if len(l.ModelArgs) == 0 || !plainValue.MatchString(c.Model) {
			return no("it does not take this model")
		}
		argv = append(argv, filled(l.ModelArgs, "{model}", c.Model)...)
	}
	if c.Effort != "" {
		if len(l.EffortArgs) == 0 || !plainValue.MatchString(c.Effort) || !slices.Contains(l.EffortLevels, c.Effort) {
			return no("it does not take this effort")
		}
		for _, one := range l.EffortArgs {
			if one == "{effort}" || effortPair.MatchString(one) {
				one = strings.Replace(one, "{effort}", c.Effort, 1)
			}
			argv = append(argv, one)
		}
	}
	argv = append(argv, c.Args...)
	if c.Session != "" {
		if !slices.Contains(l.ResumeArgs, "{session}") || !sessionID.MatchString(c.Session) {
			return no("it does not go on with this session")
		}
		argv = append(argv, filled(l.ResumeArgs, "{session}", c.Session)...)
	}
	if c.Prompt != "" {
		if err := checkPrompt(c.Prompt); err != nil {
			return no("%w", err)
		}
		n := len(l.PromptArgs)
		// Without the end of the options a prompt could be read as one.
		if n < 2 || l.PromptArgs[n-1] != "{prompt}" || l.PromptArgs[n-2] != "--" {
			return no("it takes no prompt at its start")
		}
		argv = append(append(argv, l.PromptArgs[:n-1]...), c.Prompt)
	}
	env := map[string]string{}
	if c.Terminal != "" {
		env["TERM"] = c.Terminal
	}
	maps.Copy(env, l.Environment)
	maps.Copy(env, c.Environment)
	if variable != "" {
		env[variable] = c.Gateway // the run's own variables do not change where the key goes
	}
	return Start{Argv: argv, Environment: env}, nil
}

// guestHooks is what the hooks in the guest must know of the agent.
type guestHooks struct {
	BeforeTool   string                       `json:"beforeTool,omitempty"`
	AfterTool    string                       `json:"afterTool,omitempty"`
	Tools        DefinitionHooksTools         `json:"tools"`
	Payload      DefinitionHooksPayload       `json:"payload"`
	NeverAsks    string                       `json:"neverAsks,omitempty"`
	CommandRules *DefinitionHooksCommandRules `json:"commandRules,omitempty"`
}

// Form is what the guest must know of the agent, as JSON: the files of its home, its hooks and its subagents. It is that of
// the Mac (GuestAgentForm.swift), and `{}` for an agent with nothing to say.
func (d *Definition) Form() ([]byte, error) {
	out := struct {
		Home         []DefinitionHomeItem `json:"home,omitempty"`
		Hooks        *guestHooks          `json:"hooks,omitempty"`
		Subagents    string               `json:"subagents,omitempty"`
		OwnSubagents string               `json:"ownSubagents,omitempty"`
	}{Home: d.Home}
	if h := d.Hooks; h != nil {
		out.Hooks = &guestHooks{BeforeTool: h.Moments.BeforeTool, AfterTool: h.Moments.AfterTool, NeverAsks: h.NeverAsks, CommandRules: h.CommandRules}
		if h.Tools != nil {
			out.Hooks.Tools = *h.Tools
		}
		if h.Payload != nil {
			out.Hooks.Payload = *h.Payload
		}
	}
	if f := d.Files; f != nil {
		out.Subagents, out.OwnSubagents = f.Subagents, f.OwnSubagents
	}
	return json.Marshal(out)
}

// SignIn finds a way to sign in by its id.
func (d *Definition) SignIn(id string) (DefinitionCredentialsItemChoicesItem, bool) {
	_, way, ok := d.Way("", id)
	return way, ok
}

// Way finds a way to sign in and the slot that has it. An empty slot stands for every one.
func (d *Definition) Way(slot, id string) (DefinitionCredentialsItem, DefinitionCredentialsItemChoicesItem, bool) {
	for _, s := range d.Credentials {
		for _, way := range s.Choices {
			if way.ID == id && (slot == "" || slot == s.Slot) {
				return s, way, true
			}
		}
	}
	return DefinitionCredentialsItem{}, DefinitionCredentialsItemChoicesItem{}, false
}

func filled(args []string, place, value string) []string {
	out := slices.Clone(args)
	for i, one := range out {
		if one == place {
			out[i] = value
		}
	}
	return out
}

func checkPrompt(text string) error {
	if len(text) > maxPrompt || strings.ContainsRune(text, 0) {
		return errors.New("the prompt must be 1 to 65536 bytes and hold no NUL character")
	}
	return nil
}
