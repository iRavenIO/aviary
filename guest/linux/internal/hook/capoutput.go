// Package hook holds the agent hooks the guest binary serves. A hook runs as the agent's user, started by the agent:
// it reads its input from standard input, writes its answer to standard
// output. It opens no socket. cap-output writes a long output to its own folder
// (outfile.go); read-gate reads at most 1 MiB of the file named in the call.
package hook

import (
	"bytes"
	"encoding/json"
	"io"
	"strings"
	"unicode/utf8"
)

const (
	// InputBytes is the largest hook input read. A larger input is left
	// alone: the hook prints nothing and the agent keeps the tool's output
	// as it is. This is a choice: such an output escapes
	// the cap, but the hook's memory stays bounded at a few times this
	// limit, and a fixed replacement text would hide output the hook never
	// parsed. The hook runs as the agent, so this is no boundary.
	InputBytes = 16 << 20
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

type answer struct {
	HookSpecificOutput specific `json:"hookSpecificOutput"`
}

type specific struct {
	HookEventName     string `json:"hookEventName"`
	UpdatedToolOutput any    `json:"updatedToolOutput"`
}

// capOutput returns the answer for one hook input, and false when there is
// nothing to say.
func capOutput(data []byte) ([]byte, bool) {
	// Raw bytes that are not UTF-8. The agent writes JSON as
	// UTF-8; anything else is an input this hook does not know.
	if !utf8.Valid(data) {
		return nil, false
	}
	form, in, ok := readCall(data)
	if !ok || !in.isAt(form.Hooks.AfterTool, true) {
		return nil, false
	}
	var updated any
	var changed bool
	switch {
	case in.isTool(form.Hooks.Tools.Shell):
		updated, changed = capBash(in.output)
	case in.isTool(form.Hooks.Tools.Subagent):
		updated, changed = capAgent(in.output)
	case in.isServerTool(form):
		updated, changed = capMCP(in.output)
	}
	if !changed {
		return nil, false
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(answer{specific{form.Hooks.AfterTool, updated}}); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}

// capBash cuts stdout and stderr of a Bash response object and keeps every
// other field as it came.
func capBash(raw json.RawMessage) (any, bool) {
	obj, ok := object(raw)
	// An image's base64 is in stdout: saving or cutting it would break it.
	// A part of an output (interrupted, or still running in the background) is never saved or
	// cut: a notice would call it the full output.
	if !ok || isTrue(obj["isImage"]) || partial(obj) {
		return nil, false
	}
	changed := false
	// A long output goes to a file; the cut below is the fallback.
	var texts [2]string
	for i, key := range []string{"stdout", "stderr"} {
		if v, there := obj[key]; there {
			text, ok := str(v)
			if !ok {
				return nil, false
			}
			texts[i] = text
		}
	}
	// Claude Code hands a hook at most the start of a large output and keeps the whole in a file
	// of its own, below the conversation's folder, which comes back on resume. With no stderr the
	// notice names that file and no copy is made; with stderr both are saved in one file of
	// Aviary's. When the file cannot be read whole, the response stays as it came, because Claude
	// Code's own note names the complete file.
	if v, there := obj["persistedOutputPath"]; there {
		path, ok := str(v)
		if !ok {
			return nil, false
		}
		full, ok := readPersisted(path)
		if !ok {
			return nil, false
		}
		var replacement string
		var saved bool
		if texts[1] == "" {
			replacement, saved = nameBash(path, full)
		} else {
			replacement, saved = saveBash(full, texts[1])
		}
		if !saved {
			return nil, false
		}
		obj["stdout"] = mustString(replacement)
		if _, there := obj["stderr"]; there {
			obj["stderr"] = mustString("")
		}
		delete(obj, "persistedOutputPath")
		delete(obj, "persistedOutputSize")
		return obj, true
	}
	if replacement, saved := saveBash(texts[0], texts[1]); saved {
		obj["stdout"] = mustString(replacement)
		if _, there := obj["stderr"]; there {
			obj["stderr"] = mustString("")
		}
		return obj, true
	}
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

// partial reports whether a Bash response holds only a part of the command's output: the
// command was interrupted, or it still runs as a background task.
func partial(obj map[string]json.RawMessage) bool {
	if isTrue(obj["interrupted"]) {
		return true
	}
	id := string(bytes.TrimSpace(obj["backgroundTaskId"]))
	return id != "" && id != "null" && id != `""`
}

// capAgent saves a long report of the Agent tool. The shape comes
// from a recorded PostToolUse input: tool_response is an object whose "content"
// is a list of blocks, the report being the text blocks. The text blocks are
// replaced by one block with the start and the path; other blocks and fields
// stay. Without a file the response is left as it is.
func capAgent(raw json.RawMessage) (any, bool) {
	obj, ok := object(raw)
	if !ok {
		return nil, false
	}
	var blocks []json.RawMessage
	if err := json.Unmarshal(obj["content"], &blocks); err != nil || blocks == nil {
		return nil, false
	}
	var texts []string
	var others []any
	var first map[string]json.RawMessage
	for _, b := range blocks {
		o, ok := object(b)
		if ok {
			if kind, ok := str(o["type"]); ok && kind == "text" {
				text, ok := str(o["text"])
				if !ok {
					return nil, false
				}
				if first == nil {
					first = o
				}
				texts = append(texts, text)
				continue
			}
		}
		others = append(others, b)
	}
	if first == nil {
		return nil, false
	}
	replacement, saved := saveReport(strings.Join(texts, "\n"))
	if !saved {
		return nil, false
	}
	first["text"] = mustString(replacement)
	obj["content"] = mustContent(append([]any{first}, others...))
	return obj, true
}

func mustContent(v []any) json.RawMessage {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		panic(err) // CapOutput recovers
	}
	return bytes.TrimRight(buf.Bytes(), "\n")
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
