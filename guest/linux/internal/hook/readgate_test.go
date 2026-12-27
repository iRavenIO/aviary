package hook

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// gateEnv makes a temp folder with reader.md present and points
// the form at it. It returns a folder for test files.
func gateEnv(t *testing.T) string {
	t.Helper()
	agents := t.TempDir()
	if err := os.WriteFile(filepath.Join(agents, "reader.md"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	useSubagents(t, agents)
	return t.TempDir()
}

func gateRun(t *testing.T, in []byte) []byte {
	t.Helper()
	var out bytes.Buffer
	if code := ReadGate(bytes.NewReader(in), &out); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	return out.Bytes()
}

// gateInputOf builds a Read input; extra keys of the input and of tool_input
// can be set or overridden.
func gateInputOf(t *testing.T, path string, top, tool map[string]any) []byte {
	t.Helper()
	ti := map[string]any{"file_path": path}
	for k, v := range tool {
		ti[k] = v
	}
	m := map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Read", "tool_input": ti, "cwd": "/"}
	for k, v := range top {
		m[k] = v
	}
	data, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func denied(t *testing.T, out []byte) string {
	t.Helper()
	if len(out) == 0 {
		t.Fatal("expected a denial, got nothing")
	}
	var raw map[string]map[string]string
	if err := json.Unmarshal(out, &raw); err != nil {
		t.Fatalf("answer %q: %v", out, err)
	}
	h := raw["hookSpecificOutput"]
	if h["hookEventName"] != "PreToolUse" || h["permissionDecision"] != "deny" || h["permissionDecisionReason"] == "" {
		t.Fatalf("answer %q", out)
	}
	return h["permissionDecisionReason"]
}

func writeLines(t *testing.T, dir, name string, n int, finalNewline bool) string {
	t.Helper()
	body := strings.Repeat("a\n", n)
	if !finalNewline {
		body = strings.TrimSuffix(body, "\n")
	}
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestGateLineBoundary(t *testing.T) {
	dir := gateEnv(t)
	for _, final := range []bool{true, false} {
		p200 := writeLines(t, dir, "l200", 200, final)
		if out := gateRun(t, gateInputOf(t, p200, nil, nil)); len(out) != 0 {
			t.Errorf("200 lines (final newline %v) denied", final)
		}
		p201 := writeLines(t, dir, "l201", 201, final)
		if r := denied(t, gateRun(t, gateInputOf(t, p201, nil, nil))); !strings.HasPrefix(r, "This file has 201 lines.") ||
			!strings.Contains(r, "offset and limit") || !strings.Contains(r, "`reader`") {
			t.Errorf("reason %q", r)
		}
	}
}

func TestGateByteBoundary(t *testing.T) {
	dir := gateEnv(t)
	p := filepath.Join(dir, "b")
	if err := os.WriteFile(p, []byte(strings.Repeat("x", GateBytes)), 0o600); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, gateInputOf(t, p, nil, nil)); len(out) != 0 {
		t.Error("16 KiB denied")
	}
	if err := os.WriteFile(p, []byte(strings.Repeat("x", GateBytes+1)), 0o600); err != nil {
		t.Fatal(err)
	}
	if r := denied(t, gateRun(t, gateInputOf(t, p, nil, nil))); !strings.HasPrefix(r, "This file is 17 KiB.") || !strings.Contains(r, "offset and limit") || !strings.Contains(r, "`reader`") || strings.Contains(r, "lines") {
		t.Errorf("reason %q", r)
	}
}

func TestGateLargeFileIsDeniedWithoutCounting(t *testing.T) {
	dir := gateEnv(t)
	p := filepath.Join(dir, "big")
	if err := os.WriteFile(p, []byte(strings.Repeat("x", GateRead+1)), 0o600); err != nil {
		t.Fatal(err)
	}
	if r := denied(t, gateRun(t, gateInputOf(t, p, nil, nil))); !strings.HasPrefix(r, "This file is larger than 1 MiB.") {
		t.Errorf("reason %q", r)
	}
	if err := os.WriteFile(p, append([]byte("bin\x00"), bytes.Repeat([]byte("x"), GateRead+1)...), 0o600); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, gateInputOf(t, p, nil, nil)); len(out) != 0 {
		t.Error("a large binary file was denied")
	}
}

// Each condition alone turns the denial off.
func TestGateEachConditionAloneTurnsItOff(t *testing.T) {
	dir := gateEnv(t)
	p := writeLines(t, dir, "long", 500, true)
	if denied(t, gateRun(t, gateInputOf(t, p, nil, nil))) == "" {
		t.Fatal("base case not denied")
	}
	cases := map[string][]byte{
		"offset":        gateInputOf(t, p, nil, map[string]any{"offset": 10}),
		"limit":         gateInputOf(t, p, nil, map[string]any{"limit": 50}),
		"offset zero":   gateInputOf(t, p, nil, map[string]any{"offset": 0}),
		"reader":        gateInputOf(t, p, map[string]any{"agent_type": "reader"}, nil),
		"wrong event":   gateInputOf(t, p, map[string]any{"hook_event_name": "PostToolUse"}, nil),
		"wrong tool":    gateInputOf(t, p, map[string]any{"tool_name": "Write"}, nil),
		"no event name": gateInputOf(t, p, map[string]any{"hook_event_name": nil}, nil),
	}
	for name, in := range cases {
		if out := gateRun(t, in); len(out) != 0 {
			t.Errorf("%s: denied", name)
		}
	}
	// Another subagent is not the reader: still denied.
	denied(t, gateRun(t, gateInputOf(t, p, map[string]any{"agent_type": "readerx"}, nil)))
	denied(t, gateRun(t, gateInputOf(t, p, map[string]any{"agent_type": "Reader"}, nil)))
	// Null offset or limit counts as absent.
	denied(t, gateRun(t, gateInputOf(t, p, nil, map[string]any{"offset": nil, "limit": nil})))
}

// Security: with no reader.md, a link in its place, or a folder in its place,
// the gate is off.
func TestGateOffWithoutAReaderFile(t *testing.T) {
	dir := gateEnv(t)
	p := writeLines(t, dir, "long", 500, true)
	rd := filepath.Join(subagentFolder(t), "reader.md")
	in := gateInputOf(t, p, nil, nil)
	denied(t, gateRun(t, in))

	if err := os.Remove(rd); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, in); len(out) != 0 {
		t.Error("denied without reader.md")
	}
	real := filepath.Join(dir, "real.md")
	if err := os.WriteFile(real, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(real, rd); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, in); len(out) != 0 {
		t.Error("denied with reader.md as a link")
	}
	_ = os.Remove(rd)
	if err := os.Mkdir(rd, 0o700); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, in); len(out) != 0 {
		t.Error("denied with reader.md as a folder")
	}
}

func TestGateBinaryAndSuffixesPass(t *testing.T) {
	dir := gateEnv(t)
	bin := filepath.Join(dir, "bin")
	if err := os.WriteFile(bin, append([]byte("abc\x00"), bytes.Repeat([]byte("a\n"), 1000)...), 0o600); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, gateInputOf(t, bin, nil, nil)); len(out) != 0 {
		t.Error("binary file denied")
	}
	for _, s := range []string{".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf", ".ipynb", ".PNG", ".Pdf"} {
		p := writeLines(t, dir, "f"+s, 500, true)
		if out := gateRun(t, gateInputOf(t, p, nil, nil)); len(out) != 0 {
			t.Errorf("%s denied", s)
		}
	}
	// A suffix inside the name is not a suffix.
	p := writeLines(t, dir, "x.png.txt", 500, true)
	denied(t, gateRun(t, gateInputOf(t, p, nil, nil)))
}

func TestGateNonRegularPathsPass(t *testing.T) {
	dir := gateEnv(t)
	for name, p := range map[string]string{
		"folder":  dir,
		"missing": filepath.Join(dir, "none"),
		"empty":   "",
	} {
		if out := gateRun(t, gateInputOf(t, p, nil, nil)); len(out) != 0 {
			t.Errorf("%s: denied", name)
		}
	}
	// A file it cannot read passes.
	if os.Geteuid() != 0 {
		p := writeLines(t, dir, "secret", 500, true)
		if err := os.Chmod(p, 0); err != nil {
			t.Fatal(err)
		}
		if out := gateRun(t, gateInputOf(t, p, nil, nil)); len(out) != 0 {
			t.Error("unreadable file denied")
		}
	}
}

func TestGateFollowsALinkToALargeFile(t *testing.T) {
	dir := gateEnv(t)
	target := writeLines(t, dir, "target", 500, true)
	link := filepath.Join(dir, "link")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	denied(t, gateRun(t, gateInputOf(t, link, nil, nil)))
	// A link to a folder passes.
	dl := filepath.Join(dir, "dirlink")
	if err := os.Symlink(dir, dl); err != nil {
		t.Fatal(err)
	}
	if out := gateRun(t, gateInputOf(t, dl, nil, nil)); len(out) != 0 {
		t.Error("link to a folder denied")
	}
}

// Security: a FIFO with no writer would block an open; the hook must stat first
// and never open it.
func TestGateFIFOPassesWithoutBlocking(t *testing.T) {
	dir := gateEnv(t)
	fifo := filepath.Join(dir, "fifo")
	if err := syscall.Mkfifo(fifo, 0o600); err != nil {
		t.Skipf("no FIFO here: %v", err)
	}
	link := filepath.Join(dir, "fifolink")
	if err := os.Symlink(fifo, link); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{fifo, link} {
		done := make(chan []byte, 1)
		go func() { done <- gateRun(t, gateInputOf(t, p, nil, nil)) }()
		select {
		case out := <-done:
			if len(out) != 0 {
				t.Errorf("%s: denied", p)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: the hook blocked on a FIFO", p)
		}
	}
	// A device passes too (where it exists).
	if _, err := os.Stat("/dev/zero"); err == nil {
		if out := gateRun(t, gateInputOf(t, "/dev/zero", nil, nil)); len(out) != 0 {
			t.Error("a device was denied")
		}
	}
}

func TestGateRelativePath(t *testing.T) {
	dir := gateEnv(t)
	writeLines(t, dir, "rel.txt", 500, true)
	denied(t, gateRun(t, gateInputOf(t, "rel.txt", map[string]any{"cwd": dir}, nil)))
	if out := gateRun(t, gateInputOf(t, "rel.txt", map[string]any{"cwd": nil}, nil)); len(out) != 0 {
		t.Error("relative path with no cwd denied")
	}
	if out := gateRun(t, gateInputOf(t, "rel.txt", map[string]any{"cwd": "relative/dir"}, nil)); len(out) != 0 {
		t.Error("relative path with a relative cwd denied")
	}
}

// Security: the reason is valid JSON and holds neither the path nor any content.
func TestGateReasonHoldsNoPathAndIsValidJSON(t *testing.T) {
	dir := gateEnv(t)
	name := "we\"ird\\name\x01\n\t</x>.txt"
	p := filepath.Join(dir, name)
	body := strings.Repeat("SECRET-CONTENT\n", 300)
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Skipf("odd name not allowed: %v", err)
	}
	out := gateRun(t, gateInputOf(t, p, nil, nil))
	reason := denied(t, out)
	if strings.Contains(reason, "SECRET") || strings.Contains(reason, "ird") || strings.Contains(reason, dir) {
		t.Errorf("reason leaks: %q", reason)
	}
	if want := "This file has 300 lines."; !strings.HasPrefix(reason, want) {
		t.Errorf("reason %q", reason)
	}
	if !json.Valid(out) || bytes.Contains(out, []byte(strconv.Quote(dir))) {
		t.Errorf("answer %q", out)
	}
}

func TestGateBadInputPrintsNothing(t *testing.T) {
	dir := gateEnv(t)
	p := writeLines(t, dir, "long", 500, true)
	good := gateInputOf(t, p, nil, nil)
	cases := map[string][]byte{
		"bad json":        []byte("{not json"),
		"empty":           nil,
		"array":           []byte("[]"),
		"tool_input text": []byte(`{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":"x"}`),
		"file_path num":   []byte(`{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":5}}`),
		"huge":            append(append([]byte{}, good[:len(good)-1]...), append([]byte(`,"pad":"`+strings.Repeat("a", InputBytes)), []byte(`"}`)...)...),
	}
	for name, in := range cases {
		if out := gateRun(t, in); len(out) != 0 {
			t.Errorf("%s printed %q", name, out[:min(len(out), 60)])
		}
	}
	if code := ReadGate(failingReader{}, &bytes.Buffer{}); code != 0 {
		t.Errorf("read error: exit %d", code)
	}
	if code := ReadGate(panicReader{}, &bytes.Buffer{}); code != 0 {
		t.Errorf("panic: exit %d", code)
	}
}
