package agentdef

import (
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
)

// File is a file of root that the agent reads and cannot change.
type File struct {
	Path    string
	Content []byte
}

// Managed is what Aviary writes into the settings of the agent that stand above those of a person and of a project.
type Managed struct {
	// HookSet is the text of the hook set of the run. Empty: none.
	HookSet []byte
	// Servers are the names of the MCP servers that may be used. nil: all. An empty list: none.
	Servers []string
	// NoBypass keeps the agent from turning its own questions off.
	NoBypass bool
	// Model and Models are what a policy forces or limits. Empty: nothing.
	Model  string
	Models []string
}

const (
	maxManaged = 6 << 10
	reportMode = "/usr/local/libexec/aviary-guest hook report-mode"
)

// ManagedFile makes the settings file, as the Mac's daemon does (ManagedRunSettings.swift). ok is false for an agent that
// has no such file. Each run has one, so that the agent reports its permission mode.
func (d *Definition) ManagedFile(m Managed) (f File, ok bool, err error) {
	if d.Context == nil || d.Context.ManagedSettings == "" {
		return File{}, false, nil
	}
	hooks := map[string]any{}
	if len(m.HookSet) > 0 {
		var set map[string]map[string]any
		if err := json.Unmarshal(m.HookSet, &set); err != nil || len(set) != 1 || set["hooks"] == nil {
			return File{}, false, errors.New("agentdef: a hook set is an object with the one key hooks")
		}
		hooks = set["hooks"]
	}
	if h := d.Hooks; h != nil {
		entry := map[string]any{"type": "command", "command": reportMode, "timeout": 5}
		for _, moment := range []string{h.Moments.AfterTool, h.Moments.TurnEnd, h.Moments.Prompt} {
			if moment == "" {
				continue
			}
			groups, list := hooks[moment].([]any)
			if hooks[moment] != nil && !list {
				return File{}, false, fmt.Errorf("agentdef: the hook set has no list for %s", moment)
			}
			group := map[string]any{"hooks": []any{entry}}
			if moment == h.Moments.AfterTool {
				group["matcher"] = "*"
			}
			hooks[moment] = append(groups, group)
		}
	}
	all := map[string]any{"hooks": hooks}
	if m.Servers != nil {
		names := []any{}
		for _, name := range m.Servers {
			names = append(names, map[string]any{"serverName": name})
		}
		all["allowedMcpServers"], all["allowManagedMcpServersOnly"] = names, true
	}
	// Aviary offers no auto mode: its controls count the modes without it, and the gateway refuses the calls made in it.
	permissions := map[string]any{"disableAutoMode": "disable"}
	if m.NoBypass {
		permissions["disableBypassPermissionsMode"] = "disable"
	}
	all["permissions"] = permissions
	if m.Model != "" {
		all["model"] = m.Model
	}
	if m.Models != nil {
		all["availableModels"] = m.Models
	}
	var b bytes.Buffer
	if err := write(&b, all); err != nil {
		return File{}, false, err
	}
	b.WriteByte('\n')
	if b.Len() > maxManaged {
		return File{}, false, fmt.Errorf("agentdef: the managed settings have %d bytes, and %d are the most", b.Len(), maxManaged)
	}
	return File{Path: d.Context.ManagedSettings, Content: b.Bytes()}, true, nil
}

// write gives JSON in the form of the Mac: no spaces, and keys in an order that looks at the case last.
func write(b *bytes.Buffer, v any) error {
	switch v := v.(type) {
	case map[string]any:
		b.WriteByte('{')
		for i, k := range slices.SortedFunc(maps.Keys(v), func(x, y string) int {
			return cmp.Or(strings.Compare(strings.ToLower(x), strings.ToLower(y)), strings.Compare(x, y))
		}) {
			if i > 0 {
				b.WriteByte(',')
			}
			if err := write(b, k); err != nil {
				return err
			}
			b.WriteByte(':')
			if err := write(b, v[k]); err != nil {
				return err
			}
		}
		b.WriteByte('}')
		return nil
	case []any:
		b.WriteByte('[')
		for i, one := range v {
			if i > 0 {
				b.WriteByte(',')
			}
			if err := write(b, one); err != nil {
				return err
			}
		}
		b.WriteByte(']')
		return nil
	case []string:
		list := []any{}
		for _, one := range v {
			list = append(list, one)
		}
		return write(b, list)
	}
	e := json.NewEncoder(b)
	e.SetEscapeHTML(false)
	if err := e.Encode(v); err != nil {
		return err
	}
	b.Truncate(b.Len() - 1)
	return nil
}

// RootFolders are the folders right below /etc that hold the files of root of this agent. A box whose file system cannot be
// written has to get a place for each of them.
func (d *Definition) RootFolders() []string {
	paths := []string{d.GuidePath}
	if d.Context != nil {
		paths = append(paths, d.Context.ManagedSettings)
	}
	if d.Files != nil {
		paths = append(paths, d.Files.Subagents, d.Files.Skill)
	}
	var out []string
	for _, p := range paths {
		rest, below := strings.CutPrefix(p, "/etc/")
		name, _, inside := strings.Cut(rest, "/")
		if below && inside && name != "" && !slices.Contains(out, "/etc/"+name) {
			out = append(out, "/etc/"+name)
		}
	}
	slices.Sort(out)
	return out
}
