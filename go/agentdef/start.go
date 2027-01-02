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
	if c.SignIn != "" {
		way, ok := d.SignIn(c.SignIn)
		if !ok {
			return no("it has no such way to sign in")
		}
		argv = append(argv, way.LaunchArgs...)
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
	return Start{Argv: argv, Environment: env}, nil
}

// HomeForm is what the guest must know of the agent's home, as JSON. It is empty for an agent that needs nothing there.
func (d *Definition) HomeForm() ([]byte, error) {
	if len(d.Home) == 0 {
		return nil, nil
	}
	return json.Marshal(struct {
		Home []DefinitionHomeItem `json:"home"`
	}{d.Home})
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
