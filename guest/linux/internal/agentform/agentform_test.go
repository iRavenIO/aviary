package agentform

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestShippedForms(t *testing.T) {
	files, err := filepath.Glob("../../../../tests/fixtures/agent-form/*.json")
	if err != nil || len(files) == 0 {
		t.Fatal("no fixtures", err)
	}
	for _, file := range files {
		if form, err := Load(file); err != nil || form.Hooks == nil {
			t.Errorf("%s: %v", file, err)
		}
	}
}

func TestParseRefuses(t *testing.T) {
	for _, text := range []string{
		``, `{`, `{} {}`, `{"extra":1}`,
		`{"subagents":"/etc/a/x.md"}`, `{"subagents":"/etc/../{name}.md"}`, `{"subagents":"a/{name}.md"}`,
		`{"ownSubagents":"../a"}`, `{"ownSubagents":"/a"}`,
		`{"hooks":{"tools":{"shell":"a b"},"payload":{}}}`,
		`{"hooks":{"tools":{},"payload":{"tool":"a..b"}}}`,
		`{"hooks":{"tools":{},"payload":{},"commandRules":{"system":["rules"]}}}`,
		`{"hooks":{"tools":{},"payload":{},"commandRules":{"home":["/rules"]}}}`,
		`{"hooks":{"tools":{},"payload":{},"commandRules":{"env":"HOME"}}}`,
		// No place in system, home or project.
		`{"hooks":{"tools":{},"payload":{},"commandRules":{}}}`,
		`{"hooks":{"tools":{},"payload":{},"commandRules":{"home":[]}}}`,
		`{"hooks":{"tools":{},"payload":{},"commandRules":{"envPaths":["rules"]}}}`,
		`{"hooks":{"tools":{},"payload":{},"commandRules":{"env":"A_HOME","envPaths":["rules"]}}}`,
		`{"subagents":"/` + strings.Repeat("a", Bytes) + `"}`,
	} {
		if _, err := Parse([]byte(text)); err == nil {
			t.Errorf("%.60s was read", text)
		}
	}
}

func TestWriteReplacesAndRefuses(t *testing.T) {
	file := filepath.Join(t.TempDir(), "run", "form.json")
	for _, own := range []string{"a/b", "c"} {
		if err := Write(file, []byte(`{"ownSubagents":"`+own+`"}`)); err != nil {
			t.Fatal(err)
		}
		form, err := Load(file)
		if err != nil || form.OwnSubagents != own {
			t.Fatal(form, err)
		}
	}
	if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0o644 {
		t.Error(info, err)
	}
	if err := Write(file, []byte(`{"bad":1}`)); err == nil {
		t.Error("a bad form was written")
	}
	if err := Write(file, nil); !errors.Is(err, ErrNone) {
		t.Error("a run with no form would start without its hooks: ", err)
	}
	if err := Write(file, []byte(`{}`)); err != nil {
		t.Error("an agent with nothing to say: ", err)
	}
}
