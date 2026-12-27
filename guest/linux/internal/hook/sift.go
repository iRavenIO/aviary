package hook

import (
	"bytes"
	"encoding/json"
	"io"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/guest/linux/internal/sift"
	"github.com/iRavenIO/aviary/guest/linux/internal/siftreport"
)

const (
	// PersistedBytes is the largest file at persistedOutputPath that is read.
	PersistedBytes = 4 << 20
	// PersistedAnswerBytes bounds the answer for a large output: Claude Code's own
	// note for it is about 2 KB and names the file, so an answer is worth giving only when a rule
	// made the whole output, with its recall line, this small.
	PersistedAnswerBytes = 4096
)

// newStore makes the store of the hook. Tests replace it to make its limits small.
var newStore = sift.NewStore

// Sift is `hook sift --level cap|smart` of PostToolUse (`post`). It shortens the
// output of a Bash command with the engine, stores the full output when lines were left out and
// ends the text with the recall line; the output of an MCP tool gets the cap only, as CapOutput.
// It prints nothing for an input it does not know, a bad level, a command with AVIARY_SIFT=0 in
// front, an image, an interrupted or background command, and when nothing changes. It always
// returns 0. dir is the store's folder; "" means no store.
func Sift(args []string, in io.Reader, out io.Writer, dir string) (code int) {
	defer func() {
		if recover() != nil {
			code = 0
		}
	}()
	level, ok := siftLevel(args)
	if !ok {
		return 0
	}
	data, err := io.ReadAll(io.LimitReader(in, InputBytes+1))
	if err != nil || len(data) > InputBytes {
		return 0
	}
	var store *sift.Store
	if dir != "" {
		store = newStore(dir)
	}
	if answer, ok := siftAnswer(data, level, store); ok {
		_, _ = out.Write(answer)
	}
	return 0
}

func siftLevel(args []string) (sift.Level, bool) {
	if len(args) != 2 || args[0] != "--level" {
		return 0, false
	}
	switch args[1] {
	case "cap":
		return sift.Cap, true
	case "smart":
		return sift.Smart, true
	}
	return 0, false
}

func siftAnswer(data []byte, level sift.Level, store *sift.Store) ([]byte, bool) {
	if !utf8.Valid(data) {
		return nil, false
	}
	form, in, ok := readCall(data)
	if !ok {
		return nil, false
	}
	// Every call the hook sees is counted, whatever becomes of it (the repeat).
	call := sift.Call{Session: in.session, Agent: in.subagentID, Dir: in.cwd}
	if in.isTool(form.Hooks.Tools.Shell) {
		if tin, ok := object(in.input); ok {
			call.Command, _ = str(tin["command"])
		}
	}
	var earlier sift.Earlier
	seen := false
	if store != nil && in.session != "" {
		earlier, seen = store.Tick(call)
	}
	if !in.isAt(form.Hooks.AfterTool, true) {
		return nil, false
	}
	var updated any
	var changed bool
	switch {
	case in.isTool(form.Hooks.Tools.Shell):
		if !seen {
			earlier = sift.Earlier{}
		}
		updated, changed = siftBash(in, level, store, call, earlier)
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

// siftBash returns the new tool_response of a Bash command, and false when the agent keeps the
// output as it is. Text is left out only when the store kept the full output whole and the
// recall line says how to get it back.
//
// At level smart a command that printed the same large output a moment ago gets one line in its
// place. This hook runs only for a command that ended with 0, so a
// failed command is never answered this way.
func siftBash(in hookCall, level sift.Level, store *sift.Store, call sift.Call, earlier sift.Earlier) (any, bool) {
	rawResponse := in.output
	tin, ok := object(in.input)
	if !ok {
		return nil, false
	}
	command, ok := str(tin["command"])
	// The output of aviary-sift itself is never sifted or stored again (it would store itself).
	if !ok || sift.Disabled(command) || sift.RunsRecall(command) || isTrue(tin["run_in_background"]) {
		return nil, false
	}
	obj, ok := object(rawResponse)
	if !ok {
		return nil, false
	}
	if isTrue(obj["isImage"]) || partial(obj) {
		return nil, false
	}
	stdout, ok := str(obj["stdout"])
	if !ok {
		return nil, false
	}
	stderr := ""
	if v, there := obj["stderr"]; there {
		if stderr, ok = str(v); !ok {
			return nil, false
		}
	}
	if _, there := obj["persistedOutputPath"]; there {
		return siftPersisted(obj, command, stderr, level, store)
	}
	// A read is what the agent asked to see, so it is never answered with the repeat line.
	repeatable := level == sift.Smart && store != nil && in.session != "" && in.cwd != "" && !sift.CapOnly(command)
	if repeatable && earlier.ID != "" && earlier.Same(store, stdout, stderr) {
		obj["stdout"] = mustString(sift.RepeatLine(earlier.ID, earlier.Ago))
		if _, there := obj["stderr"]; there {
			obj["stderr"] = mustString("")
		}
		siftreport.Send(siftreport.Socket, siftreport.Report{Rule: "repeat",
			BytesIn: int64(len(stdout) + len(stderr)), BytesOut: int64(len(sift.RepeatLine(earlier.ID, earlier.Ago)))})
		return obj, true
	}
	answer, changed, id := shorten(obj, command, stdout, stderr, level, store)
	if repeatable && len(stdout)+len(stderr) > sift.RepeatBytes {
		if id == "" {
			id, _ = keep(store, withLine(stdout, stderr))
		}
		if id != "" {
			store.Remember(call, stdout, stderr, id)
		}
	}
	return answer, changed
}

// shorten puts the shortened texts into obj. id names the stored full output, when one was
// stored.
func shorten(obj map[string]json.RawMessage, command, stdout, stderr string, level sift.Level, store *sift.Store) (any, bool, string) {
	id := ""
	res := sift.Sift(sift.Input{Command: command, Stdout: stdout, Stderr: stderr}, level)
	if !res.Changed {
		return nil, false, id
	}
	newOut, newErr := res.Stdout, res.Stderr
	if res.Lost {
		// Measure with the recall line first: the store is written only for a real answer.
		line := sift.RecallLine(res.LinesLeftOut, strings.Repeat("a", sift.IDLength))
		if len(withLine(lastText(newOut, newErr), line))+len(otherText(newOut, newErr)) >= len(stdout)+len(stderr) {
			return nil, false, id
		}
		var ok bool
		id, ok = keep(store, withLine(stdout, stderr))
		if !ok {
			return nil, false, ""
		}
		line = sift.RecallLine(res.LinesLeftOut, id)
		if newErr != "" {
			newErr = withLine(newErr, line)
		} else {
			newOut = withLine(newOut, line)
		}
	} else if len(newOut)+len(newErr) >= len(stdout)+len(stderr) {
		return nil, false, id
	}
	obj["stdout"] = mustString(newOut)
	if _, there := obj["stderr"]; there {
		obj["stderr"] = mustString(newErr)
	}
	siftreport.Send(siftreport.Socket, siftreport.Report{Rule: siftreport.RuleOf(res.Rule, level == sift.Cap),
		BytesIn: int64(len(stdout) + len(stderr)), BytesOut: int64(len(newOut) + len(newErr)), LinesLeftOut: int64(res.LinesLeftOut)})
	return obj, true, id
}

// lastText is the text that carries the recall line (stderr when it has text), otherText the
// other one.
func lastText(out, errOut string) string {
	if errOut != "" {
		return errOut
	}
	return out
}

func otherText(out, errOut string) string {
	if errOut != "" {
		return out
	}
	return ""
}

// keep stores full and returns its id. It fails when there is no store, the store is unsafe,
// or the store could keep only part of full (an entry over the store's limit).
func keep(store *sift.Store, full string) (string, bool) {
	if store == nil || len(full) > store.Limit() {
		return "", false
	}
	id, cut, err := store.Put(full)
	if err != nil || cut || id == "" {
		return "", false
	}
	return id, true
}

// siftPersisted answers for a large output: only at level smart, only when the
// file was read whole and is valid, stderr is empty, a rule shortened the output, the store kept
// it whole, and the answer with its recall line is at most PersistedAnswerBytes. Otherwise the
// agent keeps Claude Code's own note.
func siftPersisted(obj map[string]json.RawMessage, command, stderr string, level sift.Level, store *sift.Store) (any, bool) {
	if level != sift.Smart || stderr != "" || store == nil {
		return nil, false
	}
	path, ok := str(obj["persistedOutputPath"])
	if !ok {
		return nil, false
	}
	full, ok := readPersisted(path)
	if !ok {
		return nil, false
	}
	res := sift.Sift(sift.Input{Command: command, Stdout: full}, sift.Smart)
	if res.Rule == "" || res.Stderr != "" {
		return nil, false
	}
	line := sift.RecallLine(res.LinesLeftOut, strings.Repeat("a", sift.IDLength))
	if len(withLine(res.Stdout, line)) > PersistedAnswerBytes {
		return nil, false
	}
	id, ok := keep(store, full)
	if !ok {
		return nil, false
	}
	obj["stdout"] = mustString(withLine(res.Stdout, sift.RecallLine(res.LinesLeftOut, id)))
	if _, there := obj["stderr"]; there {
		obj["stderr"] = mustString("")
	}
	// Without the two persisted keys the model reads the new text whole.
	delete(obj, "persistedOutputPath")
	delete(obj, "persistedOutputSize")
	siftreport.Send(siftreport.Socket, siftreport.Report{Rule: siftreport.RuleOf(res.Rule, false),
		BytesIn: int64(len(full) + len(stderr)), BytesOut: int64(len(res.Stdout)), LinesLeftOut: int64(res.LinesLeftOut)})
	return obj, true
}

// readPersisted reads the file Claude Code wrote with a large output. Any doubt means false: a
// path that is not absolute, a link, not a regular file, a file of another user, a file over
// PersistedBytes, or text that is not UTF-8 or holds a NUL byte.
func readPersisted(path string) (string, bool) {
	if path == "" || !filepath.IsAbs(path) {
		return "", false
	}
	fd, err := unix.Open(path, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return "", false
	}
	defer func() { _ = unix.Close(fd) }()
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG ||
		int(st.Uid) != unix.Geteuid() || st.Size > PersistedBytes {
		return "", false
	}
	buf := make([]byte, 0, st.Size+1)
	tmp := make([]byte, 64<<10)
	for len(buf) <= PersistedBytes {
		n, err := unix.Read(fd, tmp)
		if n > 0 {
			buf = append(buf, tmp[:n]...)
		}
		if err != nil {
			if err == unix.EINTR {
				continue
			}
			return "", false
		}
		if n == 0 {
			break
		}
	}
	if len(buf) > PersistedBytes || !utf8.Valid(buf) || bytes.IndexByte(buf, 0) >= 0 {
		return "", false
	}
	return string(buf), true
}

// withLine ends text with line, on a line of its own. An empty line adds nothing.
func withLine(text, line string) string {
	if line == "" {
		return text
	}
	if text != "" && !strings.HasSuffix(text, "\n") {
		text += "\n"
	}
	return text + line
}

func isTrue(raw json.RawMessage) bool {
	return string(bytes.TrimSpace(raw)) == "true"
}
