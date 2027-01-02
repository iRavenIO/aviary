package keeper

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/agentdef"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/policy"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	noHookSet    = "none"
	mostHookSet  = 16 << 10
	mostModeNews = 64 // a guest could change its mode without an end
)

// foldable says whether av-proxy can fold the requests of the agent. It needs the token use that its decoder reads, and the
// definition names the decoder as the reader of it.
func foldable(d *agentdef.Definition) bool {
	return d.Context != nil && d.Context.Usage != "" && d.Context.Usage == d.Decoder
}

// governed is what the settings of a run and its policy say about the files of root that its agent gets.
type governed struct {
	hookSet   string
	fold      string
	subagents bool
	managed   agentdef.Managed
	noNetwork bool
	// open: a policy keeps the agent from turning its questions off, and the agent has no file that could hold that.
	open bool
}

// hasFile says whether the agent reads settings that stand above those of a project.
func (a *agent) hasFile() bool {
	return a.definition.Context != nil && a.definition.Context.ManagedSettings != ""
}

// govern reads what came out of the fold. What the agent does not have is refused and never left out in silence.
func (a *agent) govern(settings map[string]any, skips bool, p *policy.Policy) (governed, error) {
	g := governed{hookSet: noHookSet, fold: agentdef.FoldOff, subagents: a.definition.HasSubagents()}
	g.noNetwork = settings[keyMode] == pod.ModeBlocked
	if name, set := settings[keyAgentHooks].(string); set && name != noHookSet {
		if !a.hasFile() || !slices.Contains(a.definition.Context.HookSets, name) {
			return g, notHere(keyAgentHooks, "the agent has no such hook set")
		}
		text, err := readHookSet(filepath.Join(a.hookSets, a.definition.ID, name+".json"))
		if err != nil {
			return g, err
		}
		g.hookSet, g.managed.HookSet = name, text
	}
	if fold, set := settings[keyAgentFold].(string); set && fold != agentdef.FoldOff {
		if !foldable(a.definition) {
			return g, notHere(keyAgentFold, "the requests of this agent cannot be folded")
		}
		g.fold = fold
	}
	if yes, set := settings[keyAgentSubagents].(bool); set {
		if yes && !g.subagents {
			return g, notHere(keyAgentSubagents, "the agent has no place for subagents")
		}
		g.subagents = yes
	}
	if servers, set := settings[keyAgentServers].([]string); set {
		if !a.hasFile() {
			return g, notHere(keyAgentServers, "the agent has no settings that could hold the list")
		}
		g.managed.Servers = servers
	}
	barred, err := bars(p)
	if err != nil {
		return g, err
	}
	if barred && !skips {
		g.managed.NoBypass, g.open = true, !a.hasFile()
	}
	if model, _ := settings[keyAgentModel].(string); model != "" && decides(p, keyAgentModel) {
		g.managed.Model, g.managed.Models = model, a.offered(p, model)
	}
	return g, nil
}

// bars says whether a policy keeps the agent from starting without its own questions.
func bars(p *policy.Policy) (bool, error) {
	yes, err := tree(map[string]any{"v": true})
	if err != nil {
		return false, err
	}
	return p.MaySet(policy.KeyPath("run", "agent", "skipPermissions"), yes.Get("v")) != nil, nil
}

// decides says whether a policy forces or limits a key of the agent.
func decides(p *policy.Policy, key string) bool {
	return p.Force().Get("run").Get("agent").Get(key[len("run.agent."):]).Kind() != policy.Absent ||
		slices.ContainsFunc(p.Limits(), func(l policy.Limit) bool { return l.Key() == key })
}

// offered gives the models of the agent that the policy allows, and always the one of the run.
func (a *agent) offered(p *policy.Policy, model string) []string {
	out := []string{}
	if l := a.definition.Launch; l != nil {
		for _, m := range l.Models {
			t, err := tree(map[string]any{"v": m})
			if err == nil && p.MaySet(policy.KeyPath("run", "agent", "model"), t.Get("v")) == nil {
				out = append(out, m)
			}
		}
	}
	if !slices.Contains(out, model) {
		out = append(out, model)
	}
	return out
}

func readHookSet(path string) ([]byte, error) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("keeper: the hook set: %w", err)
	}
	if info.Size() > mostHookSet {
		return nil, errors.New("keeper: the hook set is too long")
	}
	return os.ReadFile(path)
}

// rootFiles are the files of root that the agent gets: its settings, its guide and its subagents.
func (a *agent) rootFiles(folder string) ([]link.RootFile, error) {
	g := a.governed
	settings, has, err := a.definition.ManagedFile(g.managed)
	if err != nil {
		return nil, err
	}
	files := a.definition.Guidance(agentdef.Facts{
		Folder: folder, NoNetwork: g.noNetwork, SkipPermissions: a.choices.SkipPermissions,
		HookSet: g.hookSet != noHookSet, Fold: g.fold, Subagents: g.subagents,
	})
	if has {
		files = append([]agentdef.File{settings}, files...)
	}
	var out []link.RootFile
	size := 0
	for _, f := range files {
		out = append(out, link.RootFile{Path: f.Path, Text: string(f.Content)})
		size += len(f.Content)
	}
	if len(out) > link.MaxRootFiles || size > link.MaxRootBytes {
		return nil, errors.New("keeper: the files of the agent are too long")
	}
	return out, nil
}

// natural are the values by which an agent runs when nobody names one, for the keys that a policy can limit.
func (a *agent) natural() map[string]any {
	if a == nil {
		return nil
	}
	return map[string]any{keyAgentSkip: false, keyAgentHooks: noHookSet, keyAgentFold: agentdef.FoldOff, keyAgentSubagents: a.definition.HasSubagents()}
}

// notes says what the policy asks of the agent and nothing can hold.
func (a *agent) notes() []run.Record {
	if a == nil || !a.governed.open {
		return nil
	}
	return []run.Record{{ID: "agent-open", Kind: "system",
		Summary: "The policy bars the agent from turning its questions off, and the agent has no settings that hold this. It starts with its questions.",
		Attrs:   map[string]any{"note": "agent-open", "key": keyAgentSkip}}}
}

// mode writes a permission mode that the agent's hook reported: one record for each change, and a last one when there are
// too many. Only the guest says so, and nothing is decided by it.
func (s *store) mode(mode string) {
	s.mu.Lock()
	s.modes.now = mode
	if s.modes.last == mode || s.modes.told > mostModeNews {
		s.mu.Unlock()
		return
	}
	s.modes.last = mode
	s.modes.told++
	full := s.modes.told > mostModeNews
	s.mu.Unlock()
	say, attrs := "Permission mode: "+mode, map[string]any{"permissionMode": mode}
	if full {
		say, attrs = "Permission mode: further changes are not recorded", map[string]any{"permissionMode": "unknown"}
	}
	s.observe(event(fromGuest, trustGuest, "system", "", say, time.Now(), attrs))
}
