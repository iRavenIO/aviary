package hook

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func managedDir(t *testing.T, names ...string) {
	t.Helper()
	dir := t.TempDir()
	for _, n := range names {
		if err := os.WriteFile(filepath.Join(dir, n+".md"), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	useSubagents(t, dir)
}

func runEffort(t *testing.T, input string) string {
	t.Helper()
	var out bytes.Buffer
	if code := CapEffort(strings.NewReader(input), &out); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	return out.String()
}

func agentInput(toolInput string) string {
	return `{"hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":` + toolInput + `}`
}

// effortUpdated decodes the updatedInput of an answer.
func effortUpdated(t *testing.T, out string) map[string]any {
	t.Helper()
	var a struct {
		H struct {
			Name     string         `json:"hookEventName"`
			Decision string         `json:"permissionDecision"`
			Updated  map[string]any `json:"updatedInput"`
		} `json:"hookSpecificOutput"`
	}
	dec := json.NewDecoder(strings.NewReader(out))
	dec.UseNumber()
	if err := dec.Decode(&a); err != nil {
		t.Fatalf("answer %q: %v", out, err)
	}
	if a.H.Name != "PreToolUse" || a.H.Decision != "allow" {
		t.Fatalf("answer %q", out)
	}
	return a.H.Updated
}

func TestCapEffortValues(t *testing.T) {
	managedDir(t, "builder")
	for _, e := range []string{"low", "medium"} {
		if out := runEffort(t, agentInput(`{"subagent_type":"x","run_in_background":true,"effort":"`+e+`"}`)); out != "" {
			t.Errorf("effort %s: %q", e, out)
		}
	}
	for _, e := range []string{"high", "xhigh", "max", "bogus", "", "LOW"} {
		// Also for a managed name: a per-call value above medium is lowered.
		for _, name := range []string{"x", "builder"} {
			got := effortUpdated(t, runEffort(t, agentInput(`{"subagent_type":"`+name+`","effort":"`+e+`"}`)))
			if got["effort"] != "medium" || got["subagent_type"] != name {
				t.Errorf("effort %q name %s: %v", e, name, got)
			}
		}
	}
	// Not a string.
	for _, e := range []string{`5`, `["max"]`, `{"a":1}`} {
		got := effortUpdated(t, runEffort(t, agentInput(`{"subagent_type":"builder","effort":`+e+`}`)))
		if got["effort"] != "medium" {
			t.Errorf("effort %s: %v", e, got)
		}
	}
}

func TestCapEffortNullMeansAbsent(t *testing.T) {
	managedDir(t, "builder")
	if out := runEffort(t, agentInput(`{"subagent_type":"builder","run_in_background":true,"effort":null}`)); out != "" {
		t.Errorf("managed name, null effort: %q", out)
	}
	got := effortUpdated(t, runEffort(t, agentInput(`{"subagent_type":"other","effort":null}`)))
	if got["effort"] != "medium" {
		t.Errorf("%v", got)
	}
}

func TestCapEffortAbsent(t *testing.T) {
	managedDir(t, "builder", "reader")
	for _, name := range []string{"builder", "reader"} {
		if out := runEffort(t, agentInput(`{"subagent_type":"`+name+`","run_in_background":false,"prompt":"p"}`)); out != "" {
			t.Errorf("managed %s: %q", name, out)
		}
	}
	for _, in := range []string{
		`{"subagent_type":"general-purpose","prompt":"p"}`,
		`{"prompt":"p"}`,
		`{"subagent_type":null}`,
		`{"subagent_type":5}`,
	} {
		got := effortUpdated(t, runEffort(t, agentInput(in)))
		if got["effort"] != "medium" {
			t.Errorf("%s: %v", in, got)
		}
	}
}

// Negative: a name that is not a plain name never reaches the file system, so a
// file outside the managed folder cannot make a subagent exempt.
func TestCapEffortNameCannotEscapeFolder(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "agents")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "outside.md"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "a.b.md"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	useSubagents(t, dir)
	long := strings.Repeat("a", 65)
	if err := os.WriteFile(filepath.Join(dir, long+".md"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{`../outside`, `..`, `a/../../outside`, `/etc/passwd`, `a\\b`, `a.b`, `a b`, ``, long, `a\u0000b`} {
		got := effortUpdated(t, runEffort(t, agentInput(`{"subagent_type":"`+name+`"}`)))
		if got["effort"] != "medium" {
			t.Errorf("name %q was exempt: %v", name, got)
		}
	}
}

// Negative: a symlink in the managed folder is not a definition (Lstat).
func TestCapEffortSymlinkNotManaged(t *testing.T) {
	managedDir(t)
	target := filepath.Join(t.TempDir(), "t.md")
	if err := os.WriteFile(target, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, filepath.Join(subagentFolder(t), "link.md")); err != nil {
		t.Fatal(err)
	}
	got := effortUpdated(t, runEffort(t, agentInput(`{"subagent_type":"link"}`)))
	if got["effort"] != "medium" {
		t.Errorf("%v", got)
	}
}

func TestCapEffortKeepsUnknownKeys(t *testing.T) {
	managedDir(t)
	in := `{"description":"d \u00e9 <b>&","prompt":"p","subagent_type":"x","run_in_background":false,"isolation":"worktree","model":"opus","n":12345678901234567890.123456789,"nest":{"a":[1,2,{"b":null}],"c":"\u0000"},"effort":"max"}`
	got := effortUpdated(t, runEffort(t, agentInput(in)))
	var want map[string]any
	dec := json.NewDecoder(strings.NewReader(in))
	dec.UseNumber()
	if err := dec.Decode(&want); err != nil {
		t.Fatal(err)
	}
	want["effort"] = "medium"
	a, _ := json.Marshal(got)
	b, _ := json.Marshal(want)
	if !bytes.Equal(a, b) {
		t.Errorf("got  %s\nwant %s", a, b)
	}
	if out := runEffort(t, agentInput(in)); !strings.Contains(out, "12345678901234567890.123456789") || !strings.Contains(out, "<b>&") {
		t.Errorf("number or text changed: %s", out)
	}
}

func TestCapEffortLargePromptKept(t *testing.T) {
	managedDir(t)
	prompt := strings.Repeat("0123456789abcdef", 64*1024) // 1 MiB
	got := effortUpdated(t, runEffort(t, agentInput(`{"subagent_type":"x","prompt":"`+prompt+`"}`)))
	if got["prompt"] != prompt || got["effort"] != "medium" {
		t.Errorf("prompt changed: len %d", len(got["prompt"].(string)))
	}
}

func TestCapEffortNothing(t *testing.T) {
	managedDir(t)
	big := agentInput(`{"subagent_type":"x","effort":"max","prompt":"` + strings.Repeat("x", InputBytes) + `"}`)
	for name, in := range map[string]string{
		"wrong event":      `{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_input":{"effort":"max"}}`,
		"no event":         `{"tool_name":"Agent","tool_input":{"effort":"max"}}`,
		"wrong tool":       `{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"effort":"max"}}`,
		"no tool":          `{"hook_event_name":"PreToolUse","tool_input":{"effort":"max"}}`,
		"broken JSON":      `{"hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{"effort":`,
		"not JSON":         `hello`,
		"empty":            ``,
		"no tool_input":    `{"hook_event_name":"PreToolUse","tool_name":"Agent"}`,
		"tool_input array": agentInput(`["max"]`),
		"tool_input null":  agentInput(`null`),
		"tool_input text":  agentInput(`"max"`),
		"oversize":         big,
	} {
		if out := runEffort(t, in); out != "" {
			t.Errorf("%s: %.100q", name, out)
		}
	}
}

// A call that does not say how it runs waits for its report, so cap-output sees it. What the
// agent asked for itself stays, and the effort of such a call is not touched without a reason.
func TestAgentCallWaitsForItsReportUnlessItSaysOtherwise(t *testing.T) {
	managedDir(t, "builder")
	for _, c := range []struct {
		in     string
		effort any
		bg     any
	}{
		{`{"subagent_type":"builder","prompt":"p"}`, nil, false},
		{`{"subagent_type":"x","effort":"low"}`, "low", false},
		{`{"subagent_type":"x","effort":"high"}`, "medium", false},
		{`{"subagent_type":"builder","run_in_background":null}`, nil, false},
		{`{"subagent_type":"x","effort":"high","run_in_background":true}`, "medium", true},
		{`{"subagent_type":"x","effort":"high","run_in_background":false}`, "medium", false},
		{`{"subagent_type":"x","effort":"high","run_in_background":"yes"}`, "medium", "yes"},
	} {
		got := effortUpdated(t, runEffort(t, agentInput(c.in)))
		if got["effort"] != c.effort || got["run_in_background"] != c.bg {
			t.Errorf("%s: %v", c.in, got)
		}
	}
	for _, bg := range []string{"true", "false"} {
		if out := runEffort(t, agentInput(`{"subagent_type":"builder","run_in_background":`+bg+`}`)); out != "" {
			t.Errorf("background %s: %q", bg, out)
		}
	}
}

func TestCapEffortKeepsTheEffortOfADefinition(t *testing.T) {
	managedDir(t)
	project, home, outside := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("HOME", home)
	write := func(base, name, text string) {
		t.Helper()
		dir := filepath.Join(base, ".claude", "agents")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name+".md"), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(project, "low", "---\nname: low\neffort: low\n---\nbody\n")
	write(home, "mid", "---\neffort: \"medium\" # cheap\n---\n")
	write(project, "high", "---\neffort: high\n---\n")
	write(project, "body", "---\nname: body\n---\neffort: low\n")
	write(project, "late", "---\n"+strings.Repeat("#\n", definitionBytes)+"effort: low\n---\n")
	write(outside, "linked", "---\neffort: low\n---\n")
	if err := os.Symlink(filepath.Join(outside, ".claude", "agents", "linked.md"),
		filepath.Join(project, ".claude", "agents", "linked.md")); err != nil {
		t.Fatal(err)
	}
	linkedFolder := t.TempDir()
	if err := os.Symlink(filepath.Join(outside, ".claude"), filepath.Join(linkedFolder, ".claude")); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		cwd, name string
		keeps     bool
	}{
		{project, "low", true}, {project, "mid", true}, {project, "high", false}, {project, "body", false},
		{project, "late", false}, {project, "linked", false}, {linkedFolder, "linked", false},
		{"relative", "low", false}, {project, "none", false},
	} {
		in := `{"hook_event_name":"PreToolUse","tool_name":"Agent","cwd":` + mustQuote(c.cwd) +
			`,"tool_input":{"subagent_type":"` + c.name + `","run_in_background":true}}`
		out := runEffort(t, in)
		if c.keeps {
			if out != "" {
				t.Errorf("%s in %s: %q", c.name, c.cwd, out)
			}
		} else if got := effortUpdated(t, out); got["effort"] != "medium" {
			t.Errorf("%s in %s: %v", c.name, c.cwd, got)
		}
	}
}
