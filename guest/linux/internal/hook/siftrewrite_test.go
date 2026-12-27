package hook

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
)

func rewriteInputFor(t *testing.T, fields map[string]any) []byte {
	t.Helper()
	base := map[string]any{
		"session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Bash",
		"permission_mode": "bypassPermissions", "tool_input": map[string]any{"command": "go test ./..."},
	}
	for k, v := range fields {
		if v == nil {
			delete(base, k)
			continue
		}
		base[k] = v
	}
	data, err := json.Marshal(base)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// The two system places noRules made.
var systemRules, systemRequirements string

// noRules points the places of the agent's command rules at empty test folders and returns the
// working folder and the home.
func noRules(t *testing.T) (string, string) {
	t.Helper()
	work, home := t.TempDir(), t.TempDir()
	oldEnv, oldHome, oldWork := environment, userHome, workingFolder
	t.Cleanup(func() { environment, userHome, workingFolder = oldEnv, oldHome, oldWork })
	environment = func(string) string { return "" }
	userHome = func() (string, error) { return home, nil }
	workingFolder = func() (string, error) { return work, nil }
	systemRules = filepath.Join(t.TempDir(), "rules")
	systemRequirements = filepath.Join(t.TempDir(), "requirements.toml")
	useForm(t, "codex", func(f *agentform.Form) {
		f.Hooks.CommandRules.System = []string{systemRules, systemRequirements}
	})
	return work, home
}

func runRewrite(t *testing.T, in []byte, args ...string) string {
	t.Helper()
	var out bytes.Buffer
	if code := SiftRewrite(args, bytes.NewReader(in), &out); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	return out.String()
}

// The answer has exactly the shape.
func TestSiftRewriteAnswer(t *testing.T) {
	noRules(t)
	got := runRewrite(t, rewriteInputFor(t, nil))
	want := `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"command":"/usr/local/bin/aviary-sift run -- go test ./..."}}}` + "\n"
	if got != want {
		t.Fatalf("got %s", got)
	}
	got = runRewrite(t, rewriteInputFor(t, map[string]any{"tool_input": map[string]any{"command": `CGO_ENABLED=0 go test -run 'A|B' ./x/...`}}))
	if !strings.Contains(got, `"command":"CGO_ENABLED=0 /usr/local/bin/aviary-sift run -- go test -run 'A|B' ./x/..."`) {
		t.Fatalf("got %s", got)
	}
}

// Negative: any doubt answers nothing, so the command runs as the agent wrote it.
func TestSiftRewriteNoAnswer(t *testing.T) {
	noRules(t)
	cmd := func(c string) map[string]any { return map[string]any{"tool_input": map[string]any{"command": c}} }
	cases := map[string][]byte{
		"asks: default":        rewriteInputFor(t, map[string]any{"permission_mode": "default"}),
		"asks: on-request":     rewriteInputFor(t, map[string]any{"permission_mode": "on-request"}),
		"mode missing":         rewriteInputFor(t, map[string]any{"permission_mode": nil}),
		"mode in another case": rewriteInputFor(t, map[string]any{"permission_mode": "BypassPermissions"}),
		"mode not a string":    rewriteInputFor(t, map[string]any{"permission_mode": true}),
		"event missing":        rewriteInputFor(t, map[string]any{"hook_event_name": nil}),
		"event PostToolUse":    rewriteInputFor(t, map[string]any{"hook_event_name": "PostToolUse"}),
		"tool not Bash":        rewriteInputFor(t, map[string]any{"tool_name": "apply_patch"}),
		"another key in input": rewriteInputFor(t, map[string]any{"tool_input": map[string]any{"command": "go test", "workdir": "/x"}}),
		"command not a string": rewriteInputFor(t, map[string]any{"tool_input": map[string]any{"command": []string{"go", "test"}}}),
		"input not an object":  rewriteInputFor(t, map[string]any{"tool_input": "go test"}),
		"compound":             rewriteInputFor(t, cmd("go test ./... && rm -rf /")),
		"pipe":                 rewriteInputFor(t, cmd("go test | tee x")),
		"substitution":         rewriteInputFor(t, cmd("go test $(rm -rf x)")),
		"backticks":            rewriteInputFor(t, cmd("go test `rm x`")),
		"redirect":             rewriteInputFor(t, cmd("go test > out")),
		"here-document":        rewriteInputFor(t, cmd("go test <<EOF")),
		"newline":              rewriteInputFor(t, cmd("go test\nrm -rf x")),
		"switched off":         rewriteInputFor(t, cmd("AVIARY_SIFT=0 go test")),
		"already wrapped":      rewriteInputFor(t, cmd("/usr/local/bin/aviary-sift run -- go test")),
		"sudo":                 rewriteInputFor(t, cmd("sudo go test")),
		"find -delete":         rewriteInputFor(t, cmd("find . -name x -delete")),
		"find -exec":           rewriteInputFor(t, cmd("find . -exec rm {} ;")),
		"rg --pre":             rewriteInputFor(t, cmd("rg --pre ./x y")),
		"git -c":               rewriteInputFor(t, cmd("git -c alias.x=!rm commit")),
		"rm -rf":               rewriteInputFor(t, cmd("rm -rf x")),
		"env sh -c":            rewriteInputFor(t, cmd(`env sh -c "rm -rf x"`)),
		"no rule":              rewriteInputFor(t, cmd("echo hello")),
		"reading":              rewriteInputFor(t, cmd("cat go.mod")),
		"not json":             []byte(`{"hook_event_name":`),
		"not utf8":             []byte("{\"tool_name\":\"Bash\xff\"}"),
		"long":                 rewriteInputFor(t, cmd("go test "+strings.Repeat("x", 9000))),
	}
	for name, in := range cases {
		if out := runRewrite(t, in); out != "" {
			t.Errorf("%s: answered %s", name, out)
		}
	}
	if out := runRewrite(t, rewriteInputFor(t, nil), "--level", "smart"); out != "" {
		t.Errorf("extra arguments: answered %s", out)
	}
}

// Negative: when Codex may have command rules of its own, a rewrite would bypass them.
func TestSiftRewriteNotWithCodexRules(t *testing.T) {
	in := func(cwd string) []byte {
		return rewriteInputFor(t, map[string]any{"cwd": cwd})
	}
	cases := map[string]func(t *testing.T) []byte{
		"CODEX_HOME rules": func(t *testing.T) []byte {
			work, _ := noRules(t)
			ch := t.TempDir()
			environment = func(name string) string {
				if name == "CODEX_HOME" {
					return ch
				}
				return ""
			}
			_ = os.MkdirAll(filepath.Join(ch, "rules"), 0o700)
			return in(work)
		},
		"home rules": func(t *testing.T) []byte {
			work, home := noRules(t)
			_ = os.MkdirAll(filepath.Join(home, ".codex", "rules"), 0o700)
			return in(work)
		},
		"system rules": func(t *testing.T) []byte {
			work, _ := noRules(t)
			_ = os.WriteFile(systemRules, nil, 0o600)
			return in(work)
		},
		"system requirements": func(t *testing.T) []byte {
			work, _ := noRules(t)
			_ = os.WriteFile(systemRequirements, []byte("[rules]\n"), 0o600)
			return in(work)
		},
		"rules in the working folder": func(t *testing.T) []byte {
			work, _ := noRules(t)
			_ = os.MkdirAll(filepath.Join(work, ".codex", "rules"), 0o700)
			return in(work)
		},
		"rules in a parent": func(t *testing.T) []byte {
			work, _ := noRules(t)
			_ = os.MkdirAll(filepath.Join(work, ".codex", "rules"), 0o700)
			sub := filepath.Join(work, "a", "b")
			_ = os.MkdirAll(sub, 0o700)
			return in(sub)
		},
		"rules as a link": func(t *testing.T) []byte {
			work, _ := noRules(t)
			_ = os.MkdirAll(filepath.Join(work, ".codex"), 0o700)
			_ = os.Symlink("/nonexistent", filepath.Join(work, ".codex", "rules"))
			return in(work)
		},
		"rules from the process folder": func(t *testing.T) []byte {
			work, _ := noRules(t)
			_ = os.MkdirAll(filepath.Join(work, ".codex", "rules"), 0o700)
			return in("") // no cwd in the input: the hook's own folder
		},
		"home unknown": func(t *testing.T) []byte {
			work, _ := noRules(t)
			userHome = func() (string, error) { return "", errors.New("no home") }
			return in(work)
		},
		"relative cwd": func(t *testing.T) []byte {
			noRules(t)
			return in("x/y")
		},
		"error while looking": func(t *testing.T) []byte {
			if os.Geteuid() == 0 {
				t.Skip("root reads every folder")
			}
			work, _ := noRules(t)
			locked := filepath.Join(work, "locked")
			_ = os.MkdirAll(filepath.Join(locked, "in"), 0o700)
			_ = os.Chmod(locked, 0o000)
			t.Cleanup(func() { _ = os.Chmod(locked, 0o700) })
			return in(filepath.Join(locked, "in"))
		},
		"too deep": func(t *testing.T) []byte {
			noRules(t)
			return in("/" + strings.Repeat("d/", maxParents+2))
		},
	}
	for name, mk := range cases {
		t.Run(name, func(t *testing.T) {
			if out := runRewrite(t, mk(t)); out != "" {
				t.Fatalf("answered %s", out)
			}
		})
	}
	// A form that names no places at all: there may be rules nobody knows of.
	t.Run("no places known", func(t *testing.T) {
		work, _ := noRules(t)
		useForm(t, "codex", func(f *agentform.Form) { f.Hooks.CommandRules = nil })
		if out := runRewrite(t, in(work)); out != "" {
			t.Fatalf("answered %s", out)
		}
	})
	// With none of them, the same input is rewritten.
	work, _ := noRules(t)
	if out := runRewrite(t, in(work)); out == "" {
		t.Fatal("no answer without rules")
	}
}
