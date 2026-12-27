package hook

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/sift"
)

type rewriteAnswer struct {
	HookSpecificOutput rewriteSpecific `json:"hookSpecificOutput"`
}

type rewriteSpecific struct {
	HookEventName      string        `json:"hookEventName"`
	PermissionDecision string        `json:"permissionDecision"`
	UpdatedInput       rewriteUpdate `json:"updatedInput"`
}

type rewriteUpdate struct {
	Command string `json:"command"`
}

// Tests replace these.
var (
	environment   = os.Getenv
	userHome      = os.UserHomeDir
	workingFolder = os.Getwd
)

// maxParents bounds the folders searched for the agent's rules above the working folder.
const maxParents = 64

// hasCommandRules tells whether the agent may have rules of its own for commands, at a place its
// form names. A rewritten command no longer matches such a rule, so it would bypass it. A form with
// no places, and any error other than "not found" while looking, count as rules present.
func hasCommandRules(rules *agentform.CommandRules, cwd string) bool {
	if rules == nil || !rules.HasPlace() {
		return true
	}
	if cwd == "" {
		var err error
		if cwd, err = workingFolder(); err != nil {
			return true
		}
	}
	if !filepath.IsAbs(cwd) {
		return true
	}
	places := slices.Clone(rules.System)
	below := func(base string, paths []string) {
		for _, p := range paths {
			places = append(places, filepath.Join(base, p))
		}
	}
	if rules.Env != "" {
		if h := environment(rules.Env); h != "" {
			below(h, rules.EnvPaths)
		}
	}
	home, err := userHome()
	if err != nil || home == "" {
		return true
	}
	below(home, rules.Home)
	dir := filepath.Clean(cwd)
	for range maxParents {
		below(dir, rules.Project)
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	if filepath.Dir(dir) != dir {
		return true // deeper than maxParents: a doubt
	}
	for _, p := range places {
		_, err := os.Lstat(p)
		switch {
		case err == nil:
			return true
		case errors.Is(err, fs.ErrNotExist), errors.Is(err, syscall.ENOTDIR):
		default:
			return true
		}
	}
	return false
}

// SiftRewrite is `hook sift-rewrite`, before a tool runs, for an agent whose hook may change a
// command (`wrap`). It answers with the shape that was found to work, rewriting the
// command to run through `aviary-sift run`, only when every condition holds: the agent's own name of
// the moment and of the shell tool, exactly the permission mode in which the agent asks nothing (a
// rewrite carries an approval), a tool input that holds only the command, and a command
// sift.Rewrite accepts. On any doubt it prints nothing, and the command runs as the agent wrote it.
// It always returns 0.
//
// It also answers nothing when the agent has command rules of its own (hasCommandRules). A limit
// that stays: a shell function with the program's name is bypassed, since aviary-sift runs the
// program found in PATH, not the function.
func SiftRewrite(args []string, in io.Reader, out io.Writer) (code int) {
	defer func() {
		if recover() != nil {
			code = 0
		}
	}()
	if len(args) != 0 {
		return 0
	}
	data, err := io.ReadAll(io.LimitReader(in, InputBytes+1))
	if err != nil || len(data) > InputBytes {
		return 0
	}
	if answer, ok := rewriteAnswerFor(data); ok {
		_, _ = out.Write(answer)
	}
	return 0
}

func rewriteAnswerFor(data []byte) ([]byte, bool) {
	if !utf8.Valid(data) {
		return nil, false
	}
	form, in, ok := readCall(data)
	if !ok || !in.isAt(form.Hooks.BeforeTool, false) || !in.isTool(form.Hooks.Tools.Shell) ||
		form.Hooks.NeverAsks == "" || in.mode != form.Hooks.NeverAsks {
		return nil, false
	}
	tin, ok := object(in.input)
	// Another key in tool_input (a folder, a time limit) would be lost by an
	// answer of the recorded shape, so such a call is left alone.
	if !ok || len(tin) != 1 {
		return nil, false
	}
	command, ok := str(tin["command"])
	if !ok {
		return nil, false
	}
	rewritten, ok := sift.Rewrite(command)
	if !ok || hasCommandRules(form.Hooks.CommandRules, in.cwd) {
		return nil, false
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(rewriteAnswer{rewriteSpecific{form.Hooks.BeforeTool, "allow", rewriteUpdate{rewritten}}}); err != nil {
		return nil, false
	}
	return buf.Bytes(), true
}
