// Package agentform reads and keeps what the guest must know of the run's agent: the part of its
// definition that the host sends in configureRun. The guest agent
// checks it and writes it to File, where the hook program, which runs as the agent's user, reads it.
package agentform

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
)

const (
	// File holds the form of the run. Its folder belongs to root, so the agent cannot change it.
	File = "/run/aviary-guest/agent-form.json"
	// Bytes is the largest form.
	Bytes = 4 << 10
)

// Form is what the guest knows of the agent.
type Form struct {
	Hooks *Hooks `json:"hooks,omitempty"`
	// Subagents is the path of one of Aviary's subagent definitions; {name} is its name.
	Subagents string `json:"subagents,omitempty"`
	// OwnSubagents is the folder of a person's own ones, below the home and below a project.
	OwnSubagents string `json:"ownSubagents,omitempty"`
	// Home are the files of the agent's home that the guest fills in or joins.
	Home []HomeFile `json:"home,omitempty"`
}

// Hooks says how the agent calls a hook.
type Hooks struct {
	// BeforeTool and AfterTool are the agent's names of the two moments.
	BeforeTool string `json:"beforeTool,omitempty"`
	AfterTool  string `json:"afterTool,omitempty"`
	Tools      Tools  `json:"tools"`
	Payload    Paths  `json:"payload"`
	// NeverAsks is the permission mode in which the agent runs a command without a question.
	NeverAsks string `json:"neverAsks,omitempty"`
	// CommandRules are the places of the agent's own rules for commands. Without them a hook
	// takes it that there are rules.
	CommandRules *CommandRules `json:"commandRules,omitempty"`
}

// Tools are the agent's names of the tools a hook looks at.
type Tools struct {
	Shell    string `json:"shell,omitempty"`
	Subagent string `json:"subagent,omitempty"`
	Read     string `json:"read,omitempty"`
	// Servers is what the name of every tool of an MCP server starts with.
	Servers string `json:"servers,omitempty"`
}

// Paths say where a value is in a hook's input: keys with a dot between them. An empty path is a
// value the agent does not send.
type Paths struct {
	Event        string `json:"event,omitempty"`
	Tool         string `json:"tool,omitempty"`
	Input        string `json:"input,omitempty"`
	Output       string `json:"output,omitempty"`
	Mode         string `json:"mode,omitempty"`
	Cwd          string `json:"cwd,omitempty"`
	Session      string `json:"session,omitempty"`
	SubagentID   string `json:"subagentId,omitempty"`
	SubagentType string `json:"subagentType,omitempty"`
}

// CommandRules are files or folders that may hold rules for commands.
type CommandRules struct {
	// System are absolute paths, and Home and Project paths below the home and below the working
	// folder and each folder above it.
	System  []string `json:"system,omitempty"`
	Home    []string `json:"home,omitempty"`
	Project []string `json:"project,omitempty"`
	// Env is a variable that names another home of the agent, and EnvPaths the paths below it.
	Env      string   `json:"env,omitempty"`
	EnvPaths []string `json:"envPaths,omitempty"`
}

// HasPlace tells whether the rules name a place that is there for every run. A variable's paths
// alone are none: the variable may be unset.
func (r *CommandRules) HasPlace() bool {
	return len(r.System)+len(r.Home)+len(r.Project) > 0
}

var (
	name = regexp.MustCompile(`^[A-Za-z0-9._-]{0,64}$`)
	path = regexp.MustCompile(`^([A-Za-z0-9_-]{1,64}(\.[A-Za-z0-9_-]{1,64}){0,7})?$`)
)

// Parse reads a form and checks it: the guest agent runs as root, so it takes no path with "..",
// and no key it does not know.
func Parse(data []byte) (*Form, error) {
	if len(data) > Bytes {
		return nil, fmt.Errorf("the agent's form holds more than %d bytes", Bytes)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	form := new(Form)
	if err := decoder.Decode(form); err != nil {
		return nil, errors.New("the agent's form is not of the known shape")
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return nil, errors.New("the agent's form has text after it")
	}
	if form.Subagents != "" && (!absolute(form.Subagents) || strings.Count(form.Subagents, "{name}") != 1) {
		return nil, errors.New("the agent's form has a bad place for subagents")
	}
	if form.OwnSubagents != "" && !relative(form.OwnSubagents) {
		return nil, errors.New("the agent's form has a bad place for a person's subagents")
	}
	if form.Hooks != nil && !form.Hooks.valid() {
		return nil, errors.New("the agent's form has a bad name or path in its hooks")
	}
	if !validHome(form.Home) {
		return nil, errors.New("the agent's form has a bad entry in its home files")
	}
	return form, nil
}

func (h *Hooks) valid() bool {
	for _, text := range []string{h.BeforeTool, h.AfterTool, h.NeverAsks, h.Tools.Shell, h.Tools.Subagent, h.Tools.Read, h.Tools.Servers} {
		if !name.MatchString(text) {
			return false
		}
	}
	p := h.Payload
	for _, text := range []string{p.Event, p.Tool, p.Input, p.Output, p.Mode, p.Cwd, p.Session, p.SubagentID, p.SubagentType} {
		if !path.MatchString(text) {
			return false
		}
	}
	rules := h.CommandRules
	if rules == nil {
		return true
	}
	// Without a place nothing tells a hook that the person has rules.
	if !rules.HasPlace() {
		return false
	}
	for _, text := range rules.System {
		if !absolute(text) {
			return false
		}
	}
	for _, list := range [][]string{rules.Home, rules.Project, rules.EnvPaths} {
		for _, text := range list {
			if !relative(text) {
				return false
			}
		}
	}
	return name.MatchString(rules.Env) && (rules.Env == "") == (len(rules.EnvPaths) == 0)
}

func absolute(text string) bool {
	return len(text) <= 255 && filepath.IsAbs(text) && filepath.Clean(text) == text && text != "/"
}

func relative(text string) bool {
	return len(text) <= 255 && filepath.IsLocal(text) && filepath.Clean(text) == text && text != "."
}

// ErrForm is in every error of a form that keeps a run from starting.
var ErrForm = errors.New("the agent's form")

// ErrNone is a run whose host says nothing of the agent. Its hooks would be off, and they protect
// the person, so the run does not start.
var ErrNone = errors.New("the host sent none, so the hooks and home files would be off")

// Write keeps the form in file for the hook program. Every user may read it; nothing in it is
// secret.
func Write(file string, data []byte) error {
	if len(data) == 0 {
		return ErrNone
	}
	if _, err := Parse(data); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return err
	}
	next := file + ".new"
	_ = os.Remove(next)
	f, err := os.OpenFile(next, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return err
	}
	_, werr := f.Write(data)
	if err := errors.Join(werr, f.Chmod(0o644), f.Close()); err != nil {
		_ = os.Remove(next)
		return err
	}
	return os.Rename(next, file)
}

// Load reads the form in file.
func Load(file string) (*Form, error) {
	f, err := os.Open(file)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	data, err := io.ReadAll(io.LimitReader(f, Bytes+1))
	if err != nil {
		return nil, err
	}
	return Parse(data)
}

// SubagentFile is the path of Aviary's subagent, "" when the agent has no place for one.
func (f *Form) SubagentFile(subagent string) string {
	return strings.ReplaceAll(f.Subagents, "{name}", subagent)
}
