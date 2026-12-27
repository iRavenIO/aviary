package hook

import (
	"bytes"
	"encoding/json"
	"go/parser"
	"go/token"
	"io"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"
)

func runHook(t *testing.T, in []byte) []byte {
	t.Helper()
	var out bytes.Buffer
	if code := CapOutput(bytes.NewReader(in), &out); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	return out.Bytes()
}

func hookInput(t *testing.T, tool string, response any) []byte {
	t.Helper()
	data, err := json.Marshal(map[string]any{
		"session_id": "s", "hook_event_name": "PostToolUse", "tool_name": tool,
		"tool_input": map[string]any{"command": "ls"}, "tool_response": response, "tool_use_id": "t1",
	})
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// updated decodes the answer and returns updatedToolOutput.
func updated(t *testing.T, out []byte) json.RawMessage {
	t.Helper()
	var a struct {
		HookSpecificOutput struct {
			HookEventName     string          `json:"hookEventName"`
			UpdatedToolOutput json.RawMessage `json:"updatedToolOutput"`
		} `json:"hookSpecificOutput"`
	}
	if err := json.Unmarshal(out, &a); err != nil {
		t.Fatalf("answer %q: %v", out, err)
	}
	if a.HookSpecificOutput.HookEventName != "PostToolUse" {
		t.Fatalf("hookEventName %q", a.HookSpecificOutput.HookEventName)
	}
	if !bytes.HasPrefix(out, []byte(`{"hookSpecificOutput":{"hookEventName":"PostToolUse","updatedToolOutput":`)) {
		t.Fatalf("answer starts %q", out[:min(len(out), 90)])
	}
	return a.HookSpecificOutput.UpdatedToolOutput
}

func checkCut(t *testing.T, got, orig string) {
	t.Helper()
	marker := "\n[Aviary cut "
	i := strings.Index(got, marker)
	if i < 0 {
		t.Fatalf("no cut line in %d bytes", len(got))
	}
	rest := got[i+len(marker):]
	j := strings.Index(rest, " bytes of this output]\n")
	n, err := strconv.Atoi(rest[:j])
	if err != nil {
		t.Fatal(err)
	}
	head, tail := got[:i], rest[j+len(" bytes of this output]\n"):]
	if !strings.HasPrefix(orig, head) || !strings.HasSuffix(orig, tail) {
		t.Error("head or tail is not from the original")
	}
	if len(head) > KeepBytes || len(tail) > KeepBytes || len(head) < KeepBytes-3 || len(tail) < KeepBytes-3 {
		t.Errorf("kept %d and %d bytes", len(head), len(tail))
	}
	if len(head)+n+len(tail) != len(orig) {
		t.Errorf("cut %d, kept %d+%d, of %d", n, len(head), len(tail), len(orig))
	}
	if !utf8.ValidString(head) || !utf8.ValidString(tail) {
		t.Error("a cut split a character")
	}
}

func TestCutKeepsShortTextAndCutsLongText(t *testing.T) {
	for _, n := range []int{0, 1, TextLimit} {
		s := strings.Repeat("a", n)
		if got, did := Cut(s); did || got != s {
			t.Errorf("%d bytes were cut", n)
		}
	}
	s := strings.Repeat("a", TextLimit+1)
	got, did := Cut(s)
	if !did {
		t.Fatal("over the limit and not cut")
	}
	checkCut(t, got, s)
	if !strings.Contains(got, "[Aviary cut 8193 bytes of this output]") {
		t.Errorf("wrong count: %q", got[KeepBytes:KeepBytes+50])
	}
}

func TestCutStaysOnUTF8Boundaries(t *testing.T) {
	// Characters of 2, 3 and 4 bytes put across both cut points.
	for _, ch := range []string{"é", "€", "😀"} {
		for shift := 0; shift < 4; shift++ {
			s := strings.Repeat("a", shift) + strings.Repeat(ch, (TextLimit*2)/len(ch))
			got, did := Cut(s)
			if !did {
				t.Fatal("not cut")
			}
			checkCut(t, got, s)
		}
	}
}

func TestBashStdoutAndStderrAreCutAndOtherFieldsKept(t *testing.T) {
	long := strings.Repeat("x", 100_000) + "END"
	in := hookInput(t, "Bash", map[string]any{
		"stdout": long, "stderr": long, "interrupted": false, "isImage": false, "extra": map[string]any{"k": []int{1, 2}},
	})
	out := runHook(t, in)
	var got map[string]json.RawMessage
	if err := json.Unmarshal(updated(t, out), &got); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"stdout", "stderr"} {
		var s string
		if err := json.Unmarshal(got[key], &s); err != nil {
			t.Fatal(err)
		}
		checkCut(t, s, long)
	}
	if string(got["interrupted"]) != "false" || string(got["isImage"]) != "false" || string(got["extra"]) != `{"k":[1,2]}` {
		t.Errorf("other fields changed: %s %s %s", got["interrupted"], got["isImage"], got["extra"])
	}
}

func TestBashWithOnlyOneLongStreamCutsThatOne(t *testing.T) {
	long := strings.Repeat("<&>", 20_000)
	out := runHook(t, hookInput(t, "Bash", map[string]any{"stdout": "short", "stderr": long, "interrupted": false}))
	var got struct{ Stdout, Stderr string }
	if err := json.Unmarshal(updated(t, out), &got); err != nil {
		t.Fatal(err)
	}
	if got.Stdout != "short" {
		t.Errorf("stdout %q", got.Stdout)
	}
	checkCut(t, got.Stderr, long)
}

func TestNothingUnderTheLimitPrintsNothing(t *testing.T) {
	cases := [][]byte{
		hookInput(t, "Bash", map[string]any{"stdout": strings.Repeat("a", TextLimit), "stderr": "", "interrupted": false}),
		hookInput(t, "mcp__srv__tool", strings.Repeat("a", TextLimit)),
		hookInput(t, "mcp__srv__tool", []any{map[string]any{"type": "text", "text": "short"}}),
	}
	for i, in := range cases {
		if out := runHook(t, in); len(out) != 0 {
			t.Errorf("case %d printed %q", i, out)
		}
	}
}

func TestMCPStringIsCut(t *testing.T) {
	long := strings.Repeat("m", 50_000)
	var got string
	if err := json.Unmarshal(updated(t, runHook(t, hookInput(t, "mcp__srv__tool", long))), &got); err != nil {
		t.Fatal(err)
	}
	checkCut(t, got, long)
}

func TestMCPTextBlocksAreCutAndOtherBlocksKept(t *testing.T) {
	long := strings.Repeat("t", 40_000)
	blocks := []any{
		map[string]any{"type": "text", "text": long, "annotations": map[string]any{"a": 1}},
		map[string]any{"type": "image", "data": strings.Repeat("A", 60_000), "mimeType": "image/png"},
		map[string]any{"type": "text", "text": "short"},
		"not a block", 7,
		map[string]any{"type": "text", "text": 5},
	}
	var got []json.RawMessage
	if err := json.Unmarshal(updated(t, runHook(t, hookInput(t, "mcp__srv__tool", blocks))), &got); err != nil {
		t.Fatal(err)
	}
	if len(got) != len(blocks) {
		t.Fatalf("%d blocks", len(got))
	}
	var first struct {
		Type, Text  string
		Annotations map[string]int
	}
	if err := json.Unmarshal(got[0], &first); err != nil || first.Type != "text" || first.Annotations["a"] != 1 {
		t.Fatalf("first block %v %v", first, err)
	}
	checkCut(t, first.Text, long)
	for i := 1; i < len(blocks); i++ {
		want, _ := json.Marshal(blocks[i])
		if string(got[i]) != string(want) {
			t.Errorf("block %d changed: %.80s", i, got[i])
		}
	}
}

// Security: every input this hook does not know prints nothing, so the agent
// keeps the original output.
func TestUnknownInputPrintsNothing(t *testing.T) {
	long := strings.Repeat("x", 50_000)
	cases := map[string][]byte{
		"empty":                {},
		"not JSON":             []byte("hello"),
		"truncated":            hookInput(t, "Bash", map[string]any{"stdout": long})[:1000],
		"a list":               []byte(`[1,2]`),
		"null":                 []byte(`null`),
		"other tool":           hookInput(t, "Read", map[string]any{"stdout": long}),
		"Bash string":          hookInput(t, "Bash", long),
		"Bash list":            hookInput(t, "Bash", []any{long}),
		"Bash stdout a number": hookInput(t, "Bash", map[string]any{"stdout": 1, "stderr": long}),
		"Bash no response":     hookInput(t, "Bash", nil),
		"MCP object":           hookInput(t, "mcp__s__t", map[string]any{"content": long}),
		"MCP number":           hookInput(t, "mcp__s__t", 42),
		"MCP null":             hookInput(t, "mcp__s__t", nil),
		"prefix only in case":  hookInput(t, "MCP__s__t", long),
		"tool name a number":   []byte(`{"tool_name":1,"tool_response":"` + long + `"}`),
		"other event":          bytes.Replace(hookInput(t, "mcp__s__t", long), []byte(`"PostToolUse"`), []byte(`"PreToolUse"`), 1),
		"invalid UTF-8": append(append([]byte(`{"tool_name":"mcp__s__t","tool_response":"`),
			bytes.Repeat([]byte{0xff, 0xfe}, 30_000)...), []byte(`"}`)...),
		"trailing garbage": append(hookInput(t, "mcp__s__t", long), []byte(" x")...),
	}
	for name, in := range cases {
		if out := runHook(t, in); len(out) != 0 {
			t.Errorf("%s printed %.80q", name, out)
		}
	}
}

// Escaped characters that are not UTF-8 (a lone surrogate) are valid JSON
// input; the answer is valid UTF-8.
func TestEscapedLoneSurrogateIsHandled(t *testing.T) {
	in := []byte(`{"tool_name":"mcp__s__t","tool_response":"` + strings.Repeat(`\ud800`, 20_000) + `"}`)
	out := runHook(t, in)
	if !utf8.Valid(out) {
		t.Fatal("answer is not UTF-8")
	}
	var s string
	if err := json.Unmarshal(updated(t, out), &s); err != nil || !strings.Contains(s, "[Aviary cut ") {
		t.Errorf("%v", err)
	}
}

// Security: an input over InputBytes prints nothing and is not held whole.
func TestHugeInputPrintsNothing(t *testing.T) {
	head := []byte(`{"tool_name":"mcp__s__t","tool_response":"`)
	body := io.MultiReader(bytes.NewReader(head), io.LimitReader(repeatReader('a'), InputBytes), strings.NewReader(`"}`))
	var out bytes.Buffer
	if code := CapOutput(body, &out); code != 0 || out.Len() != 0 {
		t.Errorf("code %d, printed %d bytes", code, out.Len())
	}
	// At the limit it is still read.
	n := InputBytes - len(head) - 2
	at := io.MultiReader(bytes.NewReader(head), io.LimitReader(repeatReader('a'), int64(n)), strings.NewReader(`"}`))
	out.Reset()
	if code := CapOutput(at, &out); code != 0 || out.Len() == 0 {
		t.Errorf("at the limit: code %d, printed %d bytes", code, out.Len())
	}
}

// Security: the boundary of InputBytes is exact. An input of exactly
// InputBytes is cut; one byte more prints nothing.
func TestInputLimitIsExact(t *testing.T) {
	head := []byte(`{"tool_name":"mcp__s__t","tool_response":"`)
	tail := []byte(`"}`)
	for _, c := range []struct {
		size  int
		print bool
	}{{InputBytes, true}, {InputBytes + 1, false}} {
		in := make([]byte, 0, c.size)
		in = append(in, head...)
		in = append(in, bytes.Repeat([]byte{'a'}, c.size-len(head)-len(tail))...)
		in = append(in, tail...)
		if len(in) != c.size {
			t.Fatalf("built %d bytes, want %d", len(in), c.size)
		}
		out := runHook(t, in)
		if printed := len(out) > 0; printed != c.print {
			t.Errorf("size %d: printed %d bytes, want printing %v", c.size, len(out), c.print)
		}
	}
}

type repeatReader byte

func (r repeatReader) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = byte(r)
	}
	return len(p), nil
}

type failingReader struct{}

func (failingReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }

type panicReader struct{}

func (panicReader) Read([]byte) (int, error) { panic("boom") }

func TestReadErrorAndPanicPrintNothing(t *testing.T) {
	for _, r := range []io.Reader{failingReader{}, panicReader{}} {
		var out bytes.Buffer
		if code := CapOutput(r, &out); code != 0 || out.Len() != 0 {
			t.Errorf("%T: code %d, printed %q", r, code, out.String())
		}
	}
}

// Security: the hook runs as the agent's user and must open no socket and
// read no file. Its package imports nothing that could.
func TestHookImportsNoFileOrNetworkPackage(t *testing.T) {
	f, err := parser.ParseFile(token.NewFileSet(), "capoutput.go", nil, parser.ImportsOnly)
	if err != nil {
		t.Fatal(err)
	}
	allowed := map[string]bool{`"bytes"`: true, `"encoding/json"`: true, `"io"`: true, `"strconv"`: true, `"strings"`: true, `"unicode/utf8"`: true}
	for _, imp := range f.Imports {
		if !allowed[imp.Path.Value] {
			t.Errorf("capoutput.go imports %s", imp.Path.Value)
		}
	}
}

// An image result holds its base64 in stdout: it is neither saved nor cut.
func TestBashImageResultIsLeftAlone(t *testing.T) {
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	data := strings.Repeat("iVBORw0KGgoAAAANSUhEUgAA", 4096)
	in := hookInput(t, "Bash", map[string]any{"stdout": data, "stderr": "", "interrupted": false, "isImage": true})
	if out := runHook(t, in); len(out) != 0 {
		t.Fatalf("an image result was changed: %.200q", out)
	}
}
