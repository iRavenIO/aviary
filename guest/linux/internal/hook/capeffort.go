package hook

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
)

const (
	// maxAgentName is the longest subagent name looked up in the managed folder.
	maxAgentName = 64
	// definitionBytes is the most read of a project's or user's definition file.
	definitionBytes = 64 << 10
)

// CapEffort is the hook "cap-effort" of PreToolUse for the tool Agent. It reads the hook input from in and writes to out either nothing (the
// call goes on as it is) or a hookSpecificOutput whose updatedInput is the
// whole tool input with "effort" set to "medium" and, when the call does not say how it runs,
// "run_in_background" set to false. It always returns 0 and never
// blocks a call: an input it does not know, a JSON error, an input over
// InputBytes or a panic all mean "nothing".
func CapEffort(in io.Reader, out io.Writer) (code int) {
	defer func() {
		if recover() != nil {
			code = 0
		}
	}()
	data, err := io.ReadAll(io.LimitReader(in, InputBytes+1))
	if err != nil || len(data) > InputBytes {
		return 0
	}
	answer, ok := capEffort(data)
	if !ok {
		return 0
	}
	_, _ = out.Write(answer)
	return 0
}

type effortAnswer struct {
	HookSpecificOutput effortSpecific `json:"hookSpecificOutput"`
}

type effortSpecific struct {
	HookEventName      string                     `json:"hookEventName"`
	PermissionDecision string                     `json:"permissionDecision"`
	UpdatedInput       map[string]json.RawMessage `json:"updatedInput"`
}

func capEffort(data []byte) ([]byte, bool) {
	form, in, ok := readCall(data)
	if !ok || !in.isAt(form.Hooks.BeforeTool, false) || !in.isTool(form.Hooks.Tools.Subagent) {
		return nil, false
	}
	// Values stay raw, so numbers, strings and nested objects of keys this hook
	// does not know come back byte for byte (compacted, not escaped).
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(in.input, &obj); err != nil || obj == nil {
		return nil, false
	}
	lowered, foreground := lowerEffort(form, obj, in.cwd), waitForReport(obj)
	if !lowered && !foreground {
		return nil, false
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(effortAnswer{effortSpecific{form.Hooks.BeforeTool, "allow", obj}}); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}

// waitForReport makes a call that does not say how it runs wait for its subagent, and reports
// whether it changed obj. Claude Code runs such a call in the background, and the whole report
// then reaches the agent as a message that no hook sees, so cap-output could not save it. Calls of one message still run side by side. An answer the agent gave itself,
// true or false, stays.
func waitForReport(obj map[string]json.RawMessage) bool {
	if raw, has := obj["run_in_background"]; has && !bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return false
	}
	obj["run_in_background"] = json.RawMessage("false")
	return true
}

// lowerEffort sets an effort above medium, or a missing one, to medium, and reports whether it
// changed obj. A call without an effort keeps none when the definition of its subagent decides it:
// Aviary's own, or one of the project (in cwd) or the user that states low or medium. A call's
// effort would override the definition's.
func lowerEffort(form *agentform.Form, obj map[string]json.RawMessage, cwd string) bool {
	var effort string
	if raw, has := obj["effort"]; has && !bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		if err := json.Unmarshal(raw, &effort); err != nil {
			effort = "" // not a string: unknown, lowered
		}
		if effort == "low" || effort == "medium" {
			return false
		}
	} else if isManagedAgent(form, obj["subagent_type"]) || statesLowEffort(form, obj["subagent_type"], cwd) {
		// Aviary's own definitions say their effort themselves.
		return false
	}
	obj["effort"] = json.RawMessage(`"medium"`)
	return true
}

// isManagedAgent reports whether raw names one of Aviary's own definition files. The name is checked before it touches the file system.
func isManagedAgent(form *agentform.Form, raw json.RawMessage) bool {
	var name string
	if json.Unmarshal(raw, &name) != nil || !validAgentName(name) {
		return false
	}
	return isSubagentFile(form.SubagentFile(name))
}

// isSubagentFile reports whether path is a regular file and no link.
func isSubagentFile(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode().IsRegular()
}

// statesLowEffort reports whether the project's or the user's definition of the subagent named
// by raw states the effort low or medium.
func statesLowEffort(form *agentform.Form, raw json.RawMessage, cwd string) bool {
	var name string
	if json.Unmarshal(raw, &name) != nil || !validAgentName(name) {
		return false
	}
	home, _ := os.UserHomeDir()
	for _, base := range []string{cwd, home} {
		if form.OwnSubagents == "" || !filepath.IsAbs(base) {
			continue
		}
		if effort := definitionEffort(base, form.OwnSubagents, name); effort == "low" || effort == "medium" {
			return true
		}
	}
	return false
}

// definitionEffort returns the effort in the front matter of base/folder/<name>.md, or
// "". No link below base is followed, only a regular file is read, and at most
// definitionBytes of it.
func definitionEffort(base, folder, name string) string {
	fd, err := unix.Open(base, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return ""
	}
	for _, part := range append(strings.Split(folder, "/"), name+".md") {
		next, err := unix.Openat(fd, part, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		_ = unix.Close(fd)
		if err != nil {
			return ""
		}
		fd = next
	}
	f := os.NewFile(uintptr(fd), name)
	defer func() { _ = f.Close() }()
	if info, err := f.Stat(); err != nil || !info.Mode().IsRegular() {
		return ""
	}
	data, err := io.ReadAll(io.LimitReader(f, definitionBytes))
	if err != nil {
		return ""
	}
	lines := strings.Split(string(data), "\n")
	if strings.TrimRight(lines[0], " \t\r") != "---" {
		return ""
	}
	effort := ""
	for _, line := range lines[1:] {
		line = strings.TrimRight(line, " \t\r")
		if line == "---" {
			return effort
		}
		if value, ok := strings.CutPrefix(line, "effort:"); ok {
			value, _, _ = strings.Cut(value, " #")
			effort = strings.Trim(strings.TrimSpace(value), `"'`)
		}
	}
	return "" // the front matter does not end within the bytes read
}

// validAgentName accepts letters, digits, '-' and '_' only, at most 64 bytes.
func validAgentName(name string) bool {
	if name == "" || len(name) > maxAgentName {
		return false
	}
	for i := 0; i < len(name); i++ {
		c := name[i]
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9', c == '-', c == '_':
		default:
			return false
		}
	}
	return true
}
