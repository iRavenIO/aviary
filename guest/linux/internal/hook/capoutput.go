// Package hook holds the agent hooks the guest binary serves (context plan,
// stage 3, ruling S4). A hook runs as the agent's user, started by the agent:
// it reads its input from standard input, writes its answer to standard
// output, and opens no socket and reads no file.
package hook

import (
	"bytes"
	"encoding/json"
	"io"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// InputBytes is the largest hook input read. A larger input is left
	// alone: the hook prints nothing and the agent keeps the tool's output
	// as it is. This is a choice (review finding L5): such an output escapes
	// the cap, but the hook's memory stays bounded at a few times this
	// limit, and a fixed replacement text would hide output the hook never
	// parsed. The hook runs as the agent, so this is no boundary.
	InputBytes = 16 << 20
	// TextLimit is the largest text kept whole. Ruling S4: 32 KiB.
	TextLimit = 32 * 1024
	// KeepBytes is what stays of a longer text at its start and at its end.
	KeepBytes = 12 * 1024
)

// CapOutput is the hook "cap-output" of PostToolUse. It reads the hook input
// from in and writes to out either nothing (the agent keeps the tool's
// output) or a hookSpecificOutput whose updatedToolOutput is the output with
// every text over TextLimit cut to its first and last KeepBytes. It always
// returns the exit code 0: an input it does not know, a JSON error or a
// panic all mean "nothing", so a wrong shape fails safe.
func CapOutput(in io.Reader, out io.Writer) (code int) {
	defer func() {
		if recover() != nil {
			code = 0
		}
	}()
	data, err := io.ReadAll(io.LimitReader(in, InputBytes+1))
	if err != nil || len(data) > InputBytes {
		return 0
	}
	answer, ok := capOutput(data)
	if !ok {
		return 0
	}
	_, _ = out.Write(answer)
	return 0
}

type input struct {
	HookEventName *string         `json:"hook_event_name"`
	ToolName      string          `json:"tool_name"`
	ToolResponse  json.RawMessage `json:"tool_response"`
}

type answer struct {
	HookSpecificOutput specific `json:"hookSpecificOutput"`
}

type specific struct {
	HookEventName     string `json:"hookEventName"`
	UpdatedToolOutput any    `json:"updatedToolOutput"`
}

const postToolUse = "PostToolUse"

// capOutput returns the answer for one hook input, and false when there is
// nothing to say.
func capOutput(data []byte) ([]byte, bool) {
	// Spec is silent: raw bytes that are not UTF-8. The agent writes JSON as
	// UTF-8; anything else is an input this hook does not know.
	if !utf8.Valid(data) {
		return nil, false
	}
	var in input
	if err := json.Unmarshal(data, &in); err != nil {
		return nil, false
	}
	if in.HookEventName != nil && *in.HookEventName != postToolUse {
		return nil, false
	}
	var updated any
	var changed bool
	switch {
	case in.ToolName == "Bash":
		updated, changed = capBash(in.ToolResponse)
	case strings.HasPrefix(in.ToolName, "mcp__"):
		updated, changed = capMCP(in.ToolResponse)
	}
	if !changed {
		return nil, false
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(answer{specific{postToolUse, updated}}); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}

// capBash cuts stdout and stderr of a Bash response object and keeps every
// other field as it came.
func capBash(raw json.RawMessage) (any, bool) {
	obj, ok := object(raw)
	if !ok {
		return nil, false
	}
	changed := false
	for _, key := range []string{"stdout", "stderr"} {
		v, there := obj[key]
		if !there {
			continue
		}
		text, ok := str(v)
		if !ok {
			return nil, false
		}
		if cut, did := Cut(text); did {
			obj[key] = mustString(cut)
			changed = true
		}
	}
	return obj, changed
}

// capMCP cuts an MCP response: a string, or the text of each content block
// of type text in a list. Other blocks are kept as they came.
func capMCP(raw json.RawMessage) (any, bool) {
	if text, ok := str(raw); ok {
		cut, did := Cut(text)
		return cut, did
	}
	var blocks []json.RawMessage
	if err := json.Unmarshal(raw, &blocks); err != nil || blocks == nil {
		return nil, false
	}
	out := make([]any, len(blocks))
	changed := false
	for i, b := range blocks {
		out[i] = b
		obj, ok := object(b)
		if !ok {
			continue
		}
		kind, ok := str(obj["type"])
		if !ok || kind != "text" {
			continue
		}
		text, ok := str(obj["text"])
		if !ok {
			continue
		}
		if cut, did := Cut(text); did {
			obj["text"] = mustString(cut)
			out[i] = obj
			changed = true
		}
	}
	return out, changed
}

func object(raw json.RawMessage) (map[string]json.RawMessage, bool) {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || raw[0] != '{' {
		return nil, false
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		return nil, false
	}
	return obj, true
}

func str(raw json.RawMessage) (string, bool) {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || raw[0] != '"' {
		return "", false
	}
	var s string
	if err := json.Unmarshal(raw, &s); err != nil {
		return "", false
	}
	return s, true
}

func mustString(s string) json.RawMessage {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(s); err != nil {
		panic(err) // a string always encodes; CapOutput recovers
	}
	return bytes.TrimRight(buf.Bytes(), "\n")
}

// Cut returns text unchanged when it holds at most TextLimit bytes.
// Otherwise it returns the first and the last KeepBytes (fewer when a UTF-8
// character would be split) with the line "[Aviary cut N bytes of this
// output]" between them, N being the bytes left out, and true.
func Cut(text string) (string, bool) {
	if len(text) <= TextLimit {
		return text, false
	}
	head := KeepBytes
	for head > 0 && !utf8.RuneStart(text[head]) {
		head--
	}
	tail := len(text) - KeepBytes
	for tail < len(text) && !utf8.RuneStart(text[tail]) {
		tail++
	}
	// Spec is silent: the line has a line break on each side.
	return text[:head] + "\n[Aviary cut " + strconv.Itoa(tail-head) + " bytes of this output]\n" + text[tail:], true
}
