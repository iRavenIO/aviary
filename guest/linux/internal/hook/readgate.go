package hook

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

// The hook "read-gate" of PreToolUse for
// the tool Read. It denies a whole-file read of a long text file and tells the
// agent to read a range or ask the reader subagent. It never blocks anything
// else: any doubt, error or panic means "nothing" and exit 0.
const (
	// GateLines and GateBytes: a file over either is denied.
	GateLines = 200
	GateBytes = 16 * 1024
	// GateRead is the most the hook reads of a file; a larger file is denied
	// without counting.
	GateRead = 1 << 20
	// textProbe is the part of a file searched for a NUL byte.
	textProbe = 8 * 1024

	readerName = "reader"
	askReader  = " Read the lines you need with offset and limit, or ask the `reader` subagent a question about it."
)

// notTextSuffixes are files Read shows as images, PDFs or notebooks.
var notTextSuffixes = []string{".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf", ".ipynb"}

// ReadGate reads the hook input from in and writes to out either nothing or a
// denial. It always returns 0.
func ReadGate(in io.Reader, out io.Writer) (code int) {
	defer func() {
		if recover() != nil {
			code = 0
		}
	}()
	data, err := io.ReadAll(io.LimitReader(in, InputBytes+1))
	if err != nil || len(data) > InputBytes {
		return 0
	}
	answer, ok := readGate(data)
	if !ok {
		return 0
	}
	_, _ = out.Write(answer)
	return 0
}

type gateToolInput struct {
	FilePath string          `json:"file_path"`
	Offset   json.RawMessage `json:"offset"`
	Limit    json.RawMessage `json:"limit"`
}

type gateAnswer struct {
	HookSpecificOutput gateSpecific `json:"hookSpecificOutput"`
}

type gateSpecific struct {
	HookEventName            string `json:"hookEventName"`
	PermissionDecision       string `json:"permissionDecision"`
	PermissionDecisionReason string `json:"permissionDecisionReason"`
}

// present reports whether a JSON value is there and not null.
func present(raw json.RawMessage) bool {
	raw = bytes.TrimSpace(raw)
	return len(raw) > 0 && !bytes.Equal(raw, []byte("null"))
}

func readGate(data []byte) ([]byte, bool) {
	form, in, ok := readCall(data)
	if !ok || !in.isAt(form.Hooks.BeforeTool, false) || !in.isTool(form.Hooks.Tools.Read) {
		return nil, false
	}
	if in.subagentType == readerName {
		return nil, false
	}
	var ti gateToolInput
	if err := json.Unmarshal(in.input, &ti); err != nil {
		return nil, false
	}
	if present(ti.Offset) || present(ti.Limit) || ti.FilePath == "" {
		return nil, false
	}
	// The gate is off when the subagents are not there (run.agent.subagents false).
	if !isSubagentFile(form.SubagentFile(readerName)) {
		return nil, false
	}
	path := ti.FilePath
	if !filepath.IsAbs(path) {
		if !filepath.IsAbs(in.cwd) {
			return nil, false
		}
		path = filepath.Join(in.cwd, path)
	}
	lower := strings.ToLower(path)
	for _, s := range notTextSuffixes {
		if strings.HasSuffix(lower, s) {
			return nil, false
		}
	}
	reason, deny := judgeFile(path)
	if !deny {
		return nil, false
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(gateAnswer{gateSpecific{form.Hooks.BeforeTool, "deny", reason}}); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}

// judgeFile returns the denial reason for a path, or false. It stats first and
// opens only a regular file, with O_NONBLOCK as a second guard, so a FIFO or a
// device can never make the hook wait. The reason holds no path and no content.
func judgeFile(path string) (string, bool) {
	fi, err := os.Stat(path) // follows a link, as Read does
	if err != nil || !fi.Mode().IsRegular() {
		return "", false
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return "", false // not readable: let Read report it
	}
	defer func() { _ = f.Close() }()
	if fi, err = f.Stat(); err != nil || !fi.Mode().IsRegular() {
		return "", false
	}
	probe := make([]byte, textProbe)
	n, err := io.ReadFull(f, probe)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return "", false
	}
	probe = probe[:n]
	if bytes.IndexByte(probe, 0) >= 0 {
		return "", false
	}
	if fi.Size() > GateRead {
		return "This file is larger than 1 MiB." + askReader, true
	}
	rest, err := io.ReadAll(io.LimitReader(f, GateRead))
	if err != nil {
		return "", false
	}
	all := string(append(probe, rest...))
	lines := countLines(all)
	if lines > GateLines {
		return "This file has " + strconv.Itoa(lines) + " lines." + askReader, true
	}
	if len(all) > GateBytes {
		return "This file is " + strconv.Itoa((len(all)+1023)/1024) + " KiB. Read the part you need with offset and limit, or ask the `reader` subagent a question about it.", true
	}
	return "", false
}
