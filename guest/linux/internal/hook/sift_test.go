package hook

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/sift"
)

func runSift(t *testing.T, dir string, in []byte, args ...string) []byte {
	t.Helper()
	if len(args) == 0 {
		args = []string{"--level", "smart"}
	}
	var out bytes.Buffer
	if code := Sift(args, bytes.NewReader(in), &out, dir); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	return out.Bytes()
}

func bashInput(t *testing.T, command string, tin map[string]any, response map[string]any) []byte {
	t.Helper()
	if tin == nil {
		tin = map[string]any{}
	}
	tin["command"] = command
	data, err := json.Marshal(map[string]any{
		"session_id": "s", "hook_event_name": "PostToolUse", "tool_name": "Bash",
		"tool_input": tin, "tool_response": response, "tool_use_id": "t1",
	})
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func response(stdout string) map[string]any {
	return map[string]any{"stdout": stdout, "stderr": "", "interrupted": false, "isImage": false, "noOutputExpected": false}
}

// repeated is an output the generic pass shortens: many equal lines.
func repeated(n int) string {
	return "start\n" + strings.Repeat("same line\n", n) + "end\n"
}

func bashResponse(t *testing.T, out []byte) map[string]json.RawMessage {
	t.Helper()
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(updated(t, out), &obj); err != nil {
		t.Fatal(err)
	}
	return obj
}

func field(t *testing.T, obj map[string]json.RawMessage, key string) string {
	t.Helper()
	s, ok := str(obj[key])
	if !ok {
		t.Fatalf("%s: %s", key, obj[key])
	}
	return s
}

var recallRe = regexp.MustCompile(`\[Aviary sifted this output: (\d+) lines left out\. Full output: aviary-sift recall ([a-z2-7]{8})\]$`)

func TestSiftBashStoresAndRecalls(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	text := repeated(50)
	obj := bashResponse(t, runSift(t, dir, bashInput(t, "make test", nil, response(text))))
	stdout := field(t, obj, "stdout")
	m := recallRe.FindStringSubmatch(stdout)
	if m == nil {
		t.Fatalf("no recall line: %q", stdout)
	}
	if len(stdout) >= len(text) {
		t.Fatal("not shorter")
	}
	got, err := sift.NewStore(dir).Get(m[2])
	if err != nil || got != text {
		t.Fatalf("stored %q %v", got, err)
	}
	if string(obj["interrupted"]) != "false" {
		t.Fatal("other fields lost")
	}
	// Level cap does the same with no rules.
	if out := runSift(t, dir, bashInput(t, "make test", nil, response(text)), "--level", "cap"); len(out) == 0 {
		t.Fatal("cap gave nothing")
	}
}

func TestSiftStderrIsSiftedAndCarriesTheLine(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	r := response("ok\n")
	r["stderr"] = repeated(40)
	obj := bashResponse(t, runSift(t, dir, bashInput(t, "make", nil, r)))
	if field(t, obj, "stdout") != "ok\n" {
		t.Fatal("stdout changed")
	}
	m := recallRe.FindStringSubmatch(field(t, obj, "stderr"))
	if m == nil {
		t.Fatalf("stderr %q", field(t, obj, "stderr"))
	}
	if got, _ := sift.NewStore(dir).Get(m[2]); got != "ok\n"+repeated(40) {
		t.Fatalf("stored %q", got)
	}
}

// Negative: every case where the agent must keep the output as it is.
func TestSiftNoAnswer(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	text := repeated(50)
	with := func(k string, v any) map[string]any { r := response(text); r[k] = v; return r }
	cases := map[string][]byte{
		"AVIARY_SIFT=0":     bashInput(t, "AVIARY_SIFT=0 make test", nil, response(text)),
		"isImage":           bashInput(t, "make", nil, with("isImage", true)),
		"interrupted":       bashInput(t, "make", nil, with("interrupted", true)),
		"background task":   bashInput(t, "make", nil, with("backgroundTaskId", "b1")),
		"run_in_background": bashInput(t, "make", map[string]any{"run_in_background": true}, response(text)),
		"unchanged":         bashInput(t, "ls", nil, response("a\nb\n")),
		"stdout not string": bashInput(t, "make", nil, with("stdout", 3)),
		"no command":        []byte(`{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{},"tool_response":{"stdout":"x"}}`),
		"other event":       []byte(`{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"x"},"tool_response":{"stdout":"x"}}`),
		"not json":          []byte(`{"hook_event_name"`),
		"not utf8":          []byte("{\"tool_name\":\"Bash\xff\"}"),
		"other tool":        []byte(`{"tool_name":"Read","tool_input":{"command":"x"},"tool_response":{"stdout":"x"}}`),
		// A subagent's report is cap-output's alone, so it is not handled twice.
		"agent report": []byte(`{"hook_event_name":"PostToolUse","tool_name":"Agent","tool_input":{"prompt":"x"},"tool_response":{"content":[{"type":"text","text":"` + strings.Repeat(`report line\n`, 2000) + `"}]}}`),
	}
	for name, in := range cases {
		if out := runSift(t, dir, in); len(out) != 0 {
			t.Errorf("%s: answered %s", name, out)
		}
	}
	for _, args := range [][]string{nil, {"--level"}, {"--level", "max"}, {"--level", "cap", "x"}, {"cap"}} {
		var out bytes.Buffer
		if code := Sift(args, bytes.NewReader(bashInput(t, "make", nil, response(text))), &out, dir); code != 0 || out.Len() != 0 {
			t.Errorf("args %q: code %d out %q", args, code, out.String())
		}
	}
}

// Negative: with no store (a link in its place), lines are never left out without a way back.
func TestSiftNoStoreGivesTheInputBack(t *testing.T) {
	base := t.TempDir()
	dir := filepath.Join(base, "aviary-sift")
	target := t.TempDir()
	if err := os.Symlink(target, dir); err != nil {
		t.Fatal(err)
	}
	if out := runSift(t, dir, bashInput(t, "make", nil, response(repeated(50)))); len(out) != 0 {
		t.Fatalf("answered without a store: %s", out)
	}
	if out := runSift(t, "", bashInput(t, "make", nil, response(repeated(50)))); len(out) != 0 {
		t.Fatalf("answered with no store: %s", out)
	}
	if names, _ := os.ReadDir(target); len(names) != 0 {
		t.Fatal("wrote through the link")
	}
}

func persisted(t *testing.T, full string) (string, map[string]any) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "tool-output.txt")
	if err := os.WriteFile(p, []byte(full), 0o600); err != nil {
		t.Fatal(err)
	}
	r := response(full[:30000] + "\n... output truncated")
	r["persistedOutputPath"] = p
	r["persistedOutputSize"] = len(full)
	return p, r
}

// largeOutput is a text over 30,000 bytes whose interesting part is at its end.
func largeOutput() string {
	var b strings.Builder
	for i := range 3000 {
		fmt.Fprintf(&b, "line %05d of a long build log\n", i)
	}
	b.WriteString("error: the last line matters\n")
	return b.String()
}

// withRule sets a rule for "make" that keeps only the lines with "error", and puts the rules
// back after the test.
func withRule(t *testing.T) {
	t.Helper()
	old := sift.CurrentRules()
	t.Cleanup(func() { sift.SetRules(old) })
	sift.SetRules(func(p sift.Program, _ sift.Args, _ sift.Input, stdout, stderr string) (string, string, string, int, bool) {
		if p != "make" {
			return "", "", "", 0, false
		}
		var kept []string
		left := 0
		for _, l := range strings.Split(strings.TrimSuffix(stdout, "\n"), "\n") {
			if strings.Contains(l, "error") {
				kept = append(kept, l)
			} else {
				left++
			}
		}
		return strings.Join(kept, "\n") + "\n", stderr, "test-errors", left, true
	})
}

// A large output is answered when a rule made it small and the store kept it whole.
func TestSiftReadsPersistedOutput(t *testing.T) {
	withRule(t)
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	full := largeOutput()
	_, r := persisted(t, full)
	obj := bashResponse(t, runSift(t, dir, bashInput(t, "make", nil, r)))
	stdout := field(t, obj, "stdout")
	if len(stdout) > PersistedAnswerBytes || !strings.HasPrefix(stdout, "error: the last line matters\n") {
		t.Fatalf("answer %q", stdout)
	}
	if _, there := obj["persistedOutputPath"]; there {
		t.Fatal("persistedOutputPath kept")
	}
	if _, there := obj["persistedOutputSize"]; there {
		t.Fatal("persistedOutputSize kept")
	}
	m := recallRe.FindStringSubmatch(stdout)
	if m == nil {
		t.Fatalf("no recall line: %q", stdout)
	}
	if got, _ := sift.NewStore(dir).Get(m[2]); got != full {
		t.Fatal("the store does not hold the whole file")
	}
}

// Negative: every other large output gets no answer, and nothing is stored.
func TestSiftPersistedNoAnswer(t *testing.T) {
	full := largeOutput()
	cases := map[string]func(t *testing.T) ([]byte, string, []string){
		"level cap": func(t *testing.T) ([]byte, string, []string) {
			withRule(t)
			_, r := persisted(t, full)
			return bashInput(t, "make", nil, r), "dir", []string{"--level", "cap"}
		},
		"no rule": func(t *testing.T) ([]byte, string, []string) {
			_, r := persisted(t, full)
			return bashInput(t, "some-tool", nil, r), "dir", nil
		},
		"answer over 4 KiB": func(t *testing.T) ([]byte, string, []string) {
			withRule(t)
			var many strings.Builder
			for i := range 400 {
				fmt.Fprintf(&many, "error %d in the build\n", i)
			}
			_, r := persisted(t, many.String()+full)
			return bashInput(t, "make", nil, r), "dir", nil
		},
		"no store": func(t *testing.T) ([]byte, string, []string) {
			withRule(t)
			_, r := persisted(t, full)
			return bashInput(t, "make", nil, r), "", nil
		},
		"store would cut": func(t *testing.T) ([]byte, string, []string) {
			withRule(t)
			small(t, 1000)
			_, r := persisted(t, full)
			return bashInput(t, "make", nil, r), "dir", nil
		},
		"stderr not empty": func(t *testing.T) ([]byte, string, []string) {
			withRule(t)
			_, r := persisted(t, full)
			r["stderr"] = "warning\n"
			return bashInput(t, "make", nil, r), "dir", nil
		},
	}
	for name, mk := range cases {
		t.Run(name, func(t *testing.T) {
			in, d, args := mk(t)
			dir := ""
			if d != "" {
				dir = filepath.Join(t.TempDir(), "aviary-sift")
			}
			if out := runSift(t, dir, in, args...); len(out) != 0 {
				t.Fatalf("answered: %.300s", out)
			}
			if dir != "" {
				if names, _ := os.ReadDir(dir); len(names) != 0 {
					t.Fatalf("stored %d entries with no answer", len(names))
				}
			}
		})
	}
}

// small makes the hook's store keep at most n bytes an entry.
func small(t *testing.T, n int) {
	t.Helper()
	old := newStore
	t.Cleanup(func() { newStore = old })
	newStore = func(dir string) *sift.Store {
		s := sift.NewStore(dir)
		s.EntryBytes = n
		return s
	}
}

// Negative: any doubt about the persisted file means no answer.
func TestSiftPersistedFileDoubts(t *testing.T) {
	withRule(t)
	full := largeOutput()
	cases := map[string]func(t *testing.T) map[string]any{
		"link": func(t *testing.T) map[string]any {
			p, r := persisted(t, full)
			l := filepath.Join(t.TempDir(), "link")
			_ = os.Symlink(p, l)
			r["persistedOutputPath"] = l
			return r
		},
		"relative": func(t *testing.T) map[string]any {
			_, r := persisted(t, full)
			r["persistedOutputPath"] = "tool-output.txt"
			return r
		},
		"folder": func(t *testing.T) map[string]any {
			_, r := persisted(t, full)
			r["persistedOutputPath"] = t.TempDir()
			return r
		},
		"fifo": func(t *testing.T) map[string]any {
			_, r := persisted(t, full)
			f := filepath.Join(t.TempDir(), "fifo")
			if err := mkfifo(f); err != nil {
				t.Skip(err)
			}
			r["persistedOutputPath"] = f
			return r
		},
		"too large": func(t *testing.T) map[string]any {
			p, r := persisted(t, full)
			if err := os.Truncate(p, PersistedBytes+1); err != nil {
				t.Fatal(err)
			}
			return r
		},
		"not utf8": func(t *testing.T) map[string]any {
			_, r := persisted(t, full)
			p := filepath.Join(t.TempDir(), "bad")
			_ = os.WriteFile(p, []byte(full+"\xff"), 0o600)
			r["persistedOutputPath"] = p
			return r
		},
		"missing": func(t *testing.T) map[string]any {
			_, r := persisted(t, full)
			r["persistedOutputPath"] = "/nonexistent/aviary/output"
			return r
		},
		"not a string": func(t *testing.T) map[string]any {
			_, r := persisted(t, full)
			r["persistedOutputPath"] = 7
			return r
		},
	}
	for name, mk := range cases {
		t.Run(name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "aviary-sift")
			if out := runSift(t, dir, bashInput(t, "make", nil, mk(t))); len(out) != 0 {
				t.Fatalf("answered: %.300s", out)
			}
		})
	}
}

// Negative: a file of another user is not read. Making one needs root.
func TestSiftPersistedOtherOwner(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root to make a file of another user")
	}
	p, r := persisted(t, largeOutput())
	if err := os.Chown(p, 65534, 65534); err != nil {
		t.Fatal(err)
	}
	out := runSift(t, filepath.Join(t.TempDir(), "s"), bashInput(t, "make", nil, r))
	if len(out) != 0 && strings.Contains(string(out), "the last line matters") {
		t.Fatal("read a file of another user")
	}
}

// MCP tools get the cap only, as cap-output, and no store.
func TestSiftMCPIsCapOnly(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	in := hookInput(t, "mcp__srv__tool", strings.Repeat("x\n", 30000))
	got := runSift(t, dir, in)
	if want := runHook(t, in); !bytes.Equal(got, want) {
		t.Fatal("MCP answer differs from cap-output")
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatal("MCP output was stored")
	}
	small := hookInput(t, "mcp__srv__tool", repeated(50))
	if out := runSift(t, dir, small); len(out) != 0 {
		t.Fatal("MCP got more than the cap")
	}
}

// Negative: the output of aviary-sift is never sifted or stored, in any form.
func TestSiftNeverSiftsRecall(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	for _, cmd := range []string{
		"aviary-sift recall abcdefgh", "cd /w && aviary-sift recall abcdefgh",
		"aviary-sift recall abcdefgh | grep x", "bash -c 'aviary-sift recall abcdefgh'",
		"/usr/local/bin/aviary-sift recall abcdefgh --from 3",
	} {
		if out := runSift(t, dir, bashInput(t, cmd, nil, response(repeated(50)))); len(out) != 0 {
			t.Errorf("%q answered", cmd)
		}
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatal("recall output was stored")
	}
}

// Negative: AVIARY_SIFT=0 in any part of the command turns Sift off.
func TestSiftOffInAnyPart(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	for _, cmd := range []string{"cd x && AVIARY_SIFT=0 make", "true; AVIARY_SIFT=0 make test"} {
		if out := runSift(t, dir, bashInput(t, cmd, nil, response(repeated(50)))); len(out) != 0 {
			t.Errorf("%q answered", cmd)
		}
	}
}

// Negative: when the store can keep only part of the output, the agent keeps it.
func TestSiftStoreThatWouldCut(t *testing.T) {
	small(t, 100)
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	if out := runSift(t, dir, bashInput(t, "make", nil, response(repeated(50)))); len(out) != 0 {
		t.Fatalf("answered with a cut entry: %s", out)
	}
	if names, _ := os.ReadDir(dir); len(names) != 0 {
		t.Fatalf("%d entries", len(names))
	}
}

// Negative: the store is written only when there is an answer. Three equal short
// lines become longer with the count and recall lines: no answer and no entry.
func TestSiftStoresOnlyForAnAnswer(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	if out := runSift(t, dir, bashInput(t, "make", nil, response("x\nx\nx\n"))); len(out) != 0 {
		t.Fatalf("answered: %s", out)
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatal("stored with no answer")
	}
}

// Colour codes only are removed without a store and without a recall line.
func TestSiftColourOnlyNeedsNoStore(t *testing.T) {
	var text, want strings.Builder
	for i := range 20 {
		fmt.Fprintf(&text, "\x1b[32mok\x1b[0m line %d\n", i)
		fmt.Fprintf(&want, "ok line %d\n", i)
	}
	obj := bashResponse(t, runSift(t, "", bashInput(t, "make", nil, response(text.String()))))
	if got := field(t, obj, "stdout"); got != want.String() {
		t.Fatalf("got %q", got)
	}
}
