package agentdef

import (
	"encoding/json"
	"os"
	"reflect"
	"strings"
	"testing"
)

const fromHere = "../../"

func claude(t *testing.T) *Definition {
	t.Helper()
	data, err := os.ReadFile(fromHere + "apps/Aviary/Resources/agents/claude-code.json")
	if err != nil {
		t.Fatal(err)
	}
	d, err := Read(data)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func hookSet(t *testing.T) []byte {
	t.Helper()
	data, err := os.ReadFile(fromHere + "apps/Aviary/Resources/hook-sets/claude-code/aviary-context.json")
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// The Mac writes these vectors (AgentFilesVectorTests.swift).
func TestTheFilesAreThoseOfTheMac(t *testing.T) {
	data, err := os.ReadFile(fromHere + "tests/fixtures/agent-files/claude-code.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		Name  string
		Input struct {
			HookSet, SkipPermissions, Subagents, DisableBypass bool
			Network, Fold, Model                               string
			Allow, AvailableModels                             []string
		}
		Files []struct{ Path, Mode, Text string }
	}
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	if len(cases) < 9 {
		t.Fatalf("only %d cases", len(cases))
	}
	d := claude(t)
	for _, c := range cases {
		t.Run(c.Name, func(t *testing.T) {
			m := Managed{Servers: c.Input.Allow, NoBypass: c.Input.DisableBypass, Model: c.Input.Model, Models: c.Input.AvailableModels}
			if c.Input.HookSet {
				m.HookSet = hookSet(t)
			}
			settings, ok, err := d.ManagedFile(m)
			if err != nil || !ok {
				t.Fatal(ok, err)
			}
			got := append([]File{settings}, d.guidance(Facts{Folder: "/workspace", NoNetwork: c.Input.Network == "blocked", SkipPermissions: c.Input.SkipPermissions,
				HookSet: c.Input.HookSet, Fold: c.Input.Fold, Subagents: c.Input.Subagents})...)
			if len(got) != len(c.Files) {
				t.Fatalf("%d files, and the Mac has %d", len(got), len(c.Files))
			}
			for i, want := range c.Files {
				if got[i].Path != want.Path || string(got[i].Content) != want.Text || want.Mode != "0644" {
					t.Errorf("%s (%s)\n%s\nis not that of the Mac\n%s", got[i].Path, want.Path, got[i].Content, want.Text)
				}
			}
		})
	}
}

func TestTheGuideOfABoxNamesNoMac(t *testing.T) {
	for _, f := range claude(t).Guidance(Facts{Folder: "/workspace", HookSet: true, Fold: FoldModel, Subagents: true}) {
		for _, word := range []string{"Mac", "VM", "virtual machine"} {
			if strings.Contains(string(f.Content), word) {
				t.Errorf("%s has the word %s", f.Path, word)
			}
		}
	}
}

func TestAManagedFileThatCannotBeMade(t *testing.T) {
	d := claude(t)
	long := make([]string, 400)
	for i := range long {
		long[i] = strings.Repeat("s", 20)
	}
	for name, m := range map[string]Managed{
		"too long":        {Servers: long},
		"no object":       {HookSet: []byte(`[]`)},
		"another key":     {HookSet: []byte(`{"hooks":{},"env":{}}`)},
		"hooks no object": {HookSet: []byte(`{"hooks":[]}`)},
		"no list":         {HookSet: []byte(`{"hooks":{"Stop":{}}}`)},
	} {
		if _, _, err := d.ManagedFile(m); err == nil {
			t.Errorf("%s: it was made", name)
		}
	}
	d.Context.ManagedSettings = ""
	if _, ok, err := d.ManagedFile(Managed{}); ok || err != nil {
		t.Error("an agent without such a file has one")
	}
}

// The guest and the Mac's daemon are tested against the same two forms.
func TestTheFormIsThatOfTheMac(t *testing.T) {
	for _, id := range []string{"claude-code", "codex"} {
		data, err := os.ReadFile(fromHere + "apps/Aviary/Resources/agents/" + id + ".json")
		if err != nil {
			t.Fatal(err)
		}
		d, err := Read(data)
		if err != nil {
			t.Fatal(err)
		}
		form, err := d.Form()
		if err != nil {
			t.Fatal(err)
		}
		want, err := os.ReadFile(fromHere + "tests/fixtures/agent-form/" + id + ".json")
		if err != nil {
			t.Fatal(err)
		}
		var a, b any
		if json.Unmarshal(form, &a) != nil || json.Unmarshal(want, &b) != nil || !reflect.DeepEqual(a, b) {
			t.Errorf("%s:\n got %s\nwant %s", id, form, want)
		}
	}
}

func TestTheFoldersOfRoot(t *testing.T) {
	if got := claude(t).RootFolders(); !reflect.DeepEqual(got, []string{"/etc/claude-code"}) {
		t.Errorf("%q", got)
	}
	d := Definition{GuidePath: ".codex/AGENTS.md", Context: &DefinitionContext{ManagedSettings: "/etc/loose.json"}}
	if got := d.RootFolders(); len(got) != 0 {
		t.Errorf("%q", got)
	}
}
