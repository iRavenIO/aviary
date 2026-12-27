package hook

import (
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/sift"
)

// listing is over sift.RepeatBytes and nothing shortens it.
func listing(n int) string {
	var b strings.Builder
	for i := range n {
		b.WriteString("line " + strconv.Itoa(i) + " of a long output that is printed as it is\n")
	}
	return b.String()
}

type call struct{ session, agent, cwd, command, stdout string }

// answer runs the hook and returns the new stdout, "" when the agent keeps the output.
func answerOf(t *testing.T, dir, level string, c call) string {
	t.Helper()
	data, err := json.Marshal(map[string]any{
		"session_id": c.session, "agent_id": c.agent, "cwd": c.cwd,
		"hook_event_name": "PostToolUse", "tool_name": "Bash",
		"tool_input": map[string]any{"command": c.command}, "tool_response": response(c.stdout),
	})
	if err != nil {
		t.Fatal(err)
	}
	out := runSift(t, dir, data, "--level", level)
	if len(out) == 0 {
		return ""
	}
	return field(t, bashResponse(t, out), "stdout")
}

func isRepeat(s string) bool {
	return strings.HasPrefix(s, "[Aviary: same output as an earlier successful run of this command, ") &&
		!strings.Contains(s, "\n")
}

func TestSiftRepeat(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	full := listing(200)
	first := call{"s", "", "/w", "make list", full}
	if got := answerOf(t, dir, "smart", first); got != "" {
		t.Fatalf("first run answered %.100q", got)
	}
	got := answerOf(t, dir, "smart", first)
	if !isRepeat(got) {
		t.Fatalf("second run: %.100q", got)
	}
	id := strings.TrimSuffix(got[strings.LastIndexByte(got, ' ')+1:], "]")
	if stored, err := sift.NewStore(dir).Get(id); err != nil || stored != full {
		t.Fatalf("recall: %v", err)
	}
	// Once: the next run shows the output, and the one after is a repeat again.
	if got := answerOf(t, dir, "smart", first); got != "" {
		t.Fatalf("third run: %.100q", got)
	}
	if !isRepeat(answerOf(t, dir, "smart", first)) {
		t.Fatal("fourth run")
	}
}

func TestSiftNoRepeat(t *testing.T) {
	full := listing(200)
	base := call{"s", "", "/w", "make list", full}
	other := func(change func(*call)) call { c := base; change(&c); return c }
	cases := map[string]call{
		"other session":  other(func(c *call) { c.session = "t" }),
		"subagent":       other(func(c *call) { c.agent = "a1" }),
		"other folder":   other(func(c *call) { c.cwd = "/v" }),
		"other command":  other(func(c *call) { c.command = "make other" }),
		"other output":   other(func(c *call) { c.stdout = full + "x\n" }),
		"no session":     other(func(c *call) { c.session = "" }),
		"no folder":      other(func(c *call) { c.cwd = "" }),
		"switched off":   other(func(c *call) { c.command = "AVIARY_SIFT=0 make list" }),
		"a read":         other(func(c *call) { c.command = "cat file" }),
		"a small output": other(func(c *call) { c.stdout = listing(20) }),
	}
	for name, c := range cases {
		dir := filepath.Join(t.TempDir(), "aviary-sift")
		first := base
		// The same pair for the cases that are about one call, not a change between two.
		if name == "no session" || name == "no folder" || name == "a read" || name == "a small output" {
			first = c
		}
		answerOf(t, dir, "smart", first)
		if got := answerOf(t, dir, "smart", c); isRepeat(got) {
			t.Errorf("%s: repeated", name)
		}
	}
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	answerOf(t, dir, "cap", base)
	if isRepeat(answerOf(t, dir, "cap", base)) || isRepeat(answerOf(t, dir, "smart", base)) {
		t.Error("level cap")
	}
}

func TestSiftRepeatBound(t *testing.T) {
	base := call{"s", "", "/w", "make list", listing(200)}
	for between, want := range map[int]bool{sift.RepeatCalls - 1: true, sift.RepeatCalls: false} {
		dir := filepath.Join(t.TempDir(), "aviary-sift")
		answerOf(t, dir, "smart", base)
		for range between {
			answerOf(t, dir, "smart", call{"s", "", "/w", "true", "x\n"})
		}
		if got := isRepeat(answerOf(t, dir, "smart", base)); got != want {
			t.Errorf("after %d commands: %v", between, got)
		}
	}
}

// The line is only given for an output the store still has.
func TestSiftRepeatStoreGone(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	base := call{"s", "", "/w", "make list", listing(200)}
	answerOf(t, dir, "smart", base)
	names, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range names {
		if sift.ValidID(e.Name()) {
			if err := os.Remove(filepath.Join(dir, e.Name())); err != nil {
				t.Fatal(err)
			}
		}
	}
	if got := answerOf(t, dir, "smart", base); got != "" {
		t.Errorf("answered %.100q", got)
	}
}

// Each run speaks of the earlier one truthfully: calls of every kind are counted, the line ages,
// and a run that printed something else or could not be compared forgets it.
func TestSiftRepeatTruth(t *testing.T) {
	base := call{"s", "", "/w", "make list", listing(200)}
	at := time.Unix(1000, 0)
	old := newStore
	t.Cleanup(func() { newStore = old })
	newStore = func(dir string) *sift.Store {
		s := sift.NewStore(dir)
		s.Now = func() time.Time { return at }
		return s
	}
	start := func() string {
		dir := filepath.Join(t.TempDir(), "aviary-sift")
		answerOf(t, dir, "smart", base)
		return dir
	}
	raw := func(dir, tool, command string, more map[string]any) {
		m := map[string]any{
			"session_id": "s", "cwd": "/w", "hook_event_name": "PostToolUse", "tool_name": tool,
			"tool_input": map[string]any{"command": command}, "tool_response": response("x\n"),
		}
		maps.Copy(m, more)
		data, err := json.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		runSift(t, dir, data)
	}
	// Five calls of kinds that get no answer.
	dir := start()
	for _, c := range [][2]string{{"Bash", "cat f"}, {"Bash", "AVIARY_SIFT=0 ls"}, {"Read", ""}, {"mcp__a__b", ""}} {
		raw(dir, c[0], c[1], nil)
	}
	if got := answerOf(t, dir, "smart", base); !strings.Contains(got, ", 5 tool calls ago. ") {
		t.Errorf("four calls between: %.120q", got)
	}
	dir = start()
	for _, c := range []string{"cat f", "AVIARY_SIFT=0 ls", "ls", "ls"} {
		raw(dir, "Bash", c, nil)
	}
	raw(dir, "Bash", "false", map[string]any{"hook_event_name": "PostToolUseFailure"})
	if got := answerOf(t, dir, "smart", base); got != "" {
		t.Errorf("five calls between: %.120q", got)
	}
	dir = start()
	if got := answerOf(t, dir, "smart", base); !strings.Contains(got, ", 1 tool call ago. ") {
		t.Errorf("at once: %.120q", got)
	}
	// Ten minutes.
	for age, want := range map[time.Duration]bool{sift.RepeatAge: true, sift.RepeatAge + time.Second: false} {
		at = time.Unix(1000, 0)
		dir = start()
		at = at.Add(age)
		if got := isRepeat(answerOf(t, dir, "smart", base)); got != want {
			t.Errorf("after %v: %v", age, got)
		}
	}
	// The same command in between, not comparable or with another output.
	for name, more := range map[string]map[string]any{
		"persisted":    {"tool_response": map[string]any{"stdout": "x", "stderr": "", "persistedOutputPath": "/nowhere"}},
		"interrupted":  {"tool_response": map[string]any{"stdout": "x", "stderr": "", "interrupted": true}},
		"other":        nil,
		"failed":       {"hook_event_name": "PostToolUseFailure"},
		"switched off": {"tool_input": map[string]any{"command": "AVIARY_SIFT=0 make list"}},
	} {
		dir = start()
		raw(dir, "Bash", "make list", more)
		if got := answerOf(t, dir, "smart", base); got != "" {
			t.Errorf("%s in between: %.120q", name, got)
		}
	}
}

// A persisted file over the limit is not read, however good its rule would be.
func TestSiftPersistedOverFourMiB(t *testing.T) {
	withRule(t)
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	for size, want := range map[int]bool{PersistedBytes - 100: true, PersistedBytes + 100: false} {
		full := strings.Repeat("plain line of a build\n", size/22) + "error: the end\n"
		_, r := persisted(t, full)
		if got := len(runSift(t, dir, bashInput(t, "make", nil, r))) > 0; got != want || size < 4<<20-200 {
			t.Errorf("%d bytes: answered %v", len(full), got)
		}
	}
}
