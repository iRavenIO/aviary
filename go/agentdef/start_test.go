package agentdef

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func shipped(t *testing.T) map[string]*Definition {
	t.Helper()
	files, _ := filepath.Glob("../../apps/Aviary/Resources/agents/*.json")
	out := map[string]*Definition{}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		d, err := Read(data)
		if err != nil {
			t.Fatal(err)
		}
		if slices.Contains(d.Guests, GuestLinux) {
			out[d.ID] = d
		}
	}
	if len(out) < 2 {
		t.Fatalf("only %d definitions", len(out))
	}
	return out
}

func oneAgent() *Definition {
	return &Definition{ID: "one", Guests: []DefinitionGuestsItem{GuestLinux}, Launch: &DefinitionLaunch{
		Argv: []string{"one"}, SkipPermissionsArgs: []string{"--yes"}, ModelArgs: []string{"--model", "{model}"},
		EffortArgs: []string{"-c", "effort={effort}"}, EffortLevels: []string{"low"}, PromptArgs: []string{"--", "{prompt}"},
		Environment: map[string]string{"A": "definition", "C": "definition"},
		Headless:    &DefinitionLaunchHeadless{Argv: []string{"one", "exec"}, SkipPermissionsArgs: []string{"-y"}},
	}, Credentials: []DefinitionCredentialsItem{{Choices: []DefinitionCredentialsItemChoicesItem{{ID: "key", LaunchArgs: []string{"-k"}}}}}}
}

func TestStart(t *testing.T) {
	all := Choices{SkipPermissions: true, Model: "m[1m]", Effort: "low", SignIn: "key", Args: []string{"--own"}, Prompt: "--do it", Terminal: "xterm",
		Environment: map[string]string{"A": "run", "B": "run", "TERM": "own"}}
	got, err := oneAgent().Start(all)
	if err != nil {
		t.Fatal(err)
	}
	if want := "one|-k|--yes|--model|m[1m]|-c|effort=low|--own|--|--do it"; strings.Join(got.Argv, "|") != want {
		t.Errorf("%q", got.Argv)
	}
	if e := got.Environment; e["A"] != "run" || e["C"] != "definition" || e["B"] != "run" || e["TERM"] != "own" {
		t.Errorf("%v", e)
	}
	all.Alone = true
	if got, err = oneAgent().Start(all); err != nil || !slices.Equal(got.Argv[:4], []string{"one", "exec", "-k", "-y"}) {
		t.Errorf("%q %v", got.Argv, err)
	}
	if d := oneAgent(); len(d.Launch.Argv) != 1 || d.Launch.PromptArgs[1] != "{prompt}" {
		t.Error("the definition was changed")
	}
}

func TestStartRefuses(t *testing.T) {
	for name, one := range map[string]struct {
		change func(*Definition)
		Choices
	}{
		"another system":             {change: func(d *Definition) { d.Guests = []DefinitionGuestsItem{"macos"} }},
		"no launch":                  {change: func(d *Definition) { d.Launch = nil }},
		"a model that is an option":  {Choices: Choices{Model: "-x"}},
		"a model with a space":       {Choices: Choices{Model: "a b"}},
		"no model taken":             {change: func(d *Definition) { d.Launch.ModelArgs = nil }, Choices: Choices{Model: "a"}},
		"an effort it does not know": {Choices: Choices{Effort: "max"}},
		"an unknown sign-in":         {Choices: Choices{SignIn: "other"}},
		"a task without a prompt":    {Choices: Choices{Alone: true}},
		"no task taken":              {change: func(d *Definition) { d.Launch.Headless = nil }, Choices: Choices{Alone: true, Prompt: "x"}},
		"a NUL":                      {Choices: Choices{Prompt: "a\x00b"}},
		"a long prompt":              {Choices: Choices{Prompt: strings.Repeat("a", 65537)}},
		"a prompt that is an option": {change: func(d *Definition) { d.Launch.PromptArgs = []string{"{prompt}"} }, Choices: Choices{Prompt: "x"}},
		"always asks":                {change: func(d *Definition) { d.Launch.SkipPermissionsArgs = nil }, Choices: Choices{SkipPermissions: true}},
	} {
		d := oneAgent()
		if one.change != nil {
			one.change(d)
		}
		if got, err := d.Start(one.Choices); err == nil {
			t.Errorf("%s: %q", name, got.Argv)
		}
	}
}

func TestEveryShippedAgentStarts(t *testing.T) {
	for id, d := range shipped(t) {
		for _, alone := range []bool{false, true} {
			got, err := d.Start(Choices{Alone: alone, Prompt: "say hello", SkipPermissions: true})
			if err != nil || got.Argv[0] != d.Command || got.Argv[len(got.Argv)-1] != "say hello" {
				t.Errorf("%s: %q %v", id, got.Argv, err)
			}
		}
		for _, slot := range d.Credentials {
			for _, way := range slot.Choices {
				c, other := Choices{SignIn: way.ID}, Choices{SignIn: way.ID, Gateway: "https://models.example.com/x"}
				if way.ModelGateway != nil {
					c, other = other, c
				}
				if _, err := d.Start(c); err != nil {
					t.Errorf("%s: %s: %v", id, way.ID, err)
				}
				if _, err := d.Start(other); err == nil {
					t.Errorf("%s: %s: the address of a model gateway does not matter", id, way.ID)
				}
			}
		}
	}
}
