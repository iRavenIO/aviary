// Package defaults reads the built-in values of Aviary: the default tree, the profiles, the
// protected and excluded files, the rules an agent definition names and the country table. The
// Swift daemon reads the same files. A file that is missing or damaged is an error, and an error
// means that nothing starts: it never means "no rules".
package defaults

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"slices"
)

// The files Load reads, with the layout of the app's Contents/Resources.
const (
	DefaultsFile = "defaults.json"
	RulesFile    = "built-in-rules/rules.json"
	GeoFile      = "geoip.bin"
)

const maxFileBytes = 1 << 20

// Set holds everything Load read.
type Set struct {
	file file
	// Rules holds, for each rule id an agent definition may name, its rules as they are written.
	Rules map[string][]json.RawMessage
	Geo   *GeoTable
}

// Profile is one security profile. Apply is empty where changes are written straight to the
// project.
type Profile struct {
	Filesystem string `json:"filesystem"`
	Network    string `json:"network"`
	User       string `json:"user"`
	Apply      string `json:"apply,omitempty"`
}

// Protected is one group of protected file patterns.
type Protected struct {
	Group           string   `json:"group"`
	DirectMountOnly bool     `json:"directMountOnly"`
	Patterns        []string `json:"patterns"`
}

// Exclude is one pattern of the files that never enter a workspace.
type Exclude struct {
	Pattern           string   `json:"pattern"`
	Exceptions        []string `json:"exceptions,omitempty"`
	OnlyWithAuthToken bool     `json:"onlyWithAuthToken,omitempty"`
}

// Overlay is one difference of the first version from the default tree.
type Overlay struct {
	Key      string `json:"key"`
	Value    any    `json:"value"`
	GateRule string `json:"gateRule"`
	Source   string `json:"source"`
}

type file struct {
	Tree           map[string]any `json:"tree"`
	StandardMemory struct {
		CeilingGB        int    `json:"ceilingGB"`
		TenthsOfPhysical uint64 `json:"tenthsOfPhysical"`
	} `json:"standardMemory"`
	Profiles map[string]Profile `json:"profiles"`
	V1       struct {
		BundledAgents []string  `json:"bundledAgents"`
		Overlay       []Overlay `json:"overlay"`
	} `json:"v1"`
	Protected []Protected `json:"protected"`
	Excludes  []Exclude   `json:"excludes"`
}

// Load reads and checks the three files of dir.
func Load(dir fs.FS) (*Set, error) {
	set := &Set{}
	data, err := read(dir, DefaultsFile, maxFileBytes)
	if err != nil {
		return nil, err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	decoder.UseNumber()
	if err := decoder.Decode(&set.file); err != nil {
		return nil, fault(DefaultsFile, err)
	}
	if _, err := decoder.Token(); err != io.EOF {
		return nil, fault(DefaultsFile, errors.New("text after the value"))
	}
	if err := set.check(); err != nil {
		return nil, fault(DefaultsFile, err)
	}
	if data, err = read(dir, RulesFile, maxFileBytes); err != nil {
		return nil, err
	}
	if set.Rules, err = readRules(data); err != nil {
		return nil, fault(RulesFile, err)
	}
	if data, err = read(dir, GeoFile, 64<<20); err != nil {
		return nil, err
	}
	if set.Geo, err = ReadGeoTable(data); err != nil {
		return nil, fault(GeoFile, err)
	}
	for _, code := range set.BlockedCountries() {
		if !set.Geo.Known(code) {
			return nil, fault(GeoFile, fmt.Errorf("the blocked country %q is not in the table", code))
		}
	}
	return set, nil
}

func fault(name string, err error) error {
	return fmt.Errorf("built-in file %s cannot be used: %w", name, err)
}

func read(dir fs.FS, name string, limit int64) ([]byte, error) {
	f, err := dir.Open(name)
	if err != nil {
		return nil, fault(name, err)
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, fault(name, err)
	}
	if int64(len(data)) > limit {
		return nil, fault(name, errors.New("it is too large"))
	}
	return data, nil
}

// readRules checks what a keeper relies on: each rule names itself and its host. The full schema
// (schemas/rule.schema.json) is checked by the daemon and by the gateway that gets the rule.
func readRules(data []byte) (map[string][]json.RawMessage, error) {
	var rules map[string][]json.RawMessage
	if err := json.Unmarshal(data, &rules); err != nil {
		return nil, err
	}
	if len(rules) == 0 {
		return nil, errors.New("it names no rules")
	}
	for id, list := range rules {
		if len(list) == 0 {
			return nil, fmt.Errorf("%q has no rules", id)
		}
		for _, raw := range list {
			var rule struct{ ID, Host string }
			if err := json.Unmarshal(raw, &rule); err != nil || rule.ID == "" || rule.Host == "" {
				return nil, fmt.Errorf("a rule of %q has no id or host", id)
			}
		}
	}
	return rules, nil
}

func (s *Set) check() error {
	f := &s.file
	if f.StandardMemory.CeilingGB < 1 || f.StandardMemory.TenthsOfPhysical < 1 {
		return errors.New("standardMemory is incomplete")
	}
	if len(f.Excludes) == 0 || len(f.Protected) == 0 || len(f.V1.BundledAgents) == 0 {
		return errors.New("excludes, protected or v1.bundledAgents is empty")
	}
	for _, group := range f.Protected {
		if group.Group == "" || len(group.Patterns) == 0 || slices.Contains(group.Patterns, "") {
			return errors.New("a protected group is incomplete")
		}
	}
	for _, exclude := range f.Excludes {
		if exclude.Pattern == "" {
			return errors.New("an exclude has no pattern")
		}
	}
	for _, name := range []string{"strict", "open-network", "direct", "full-access"} {
		p, ok := f.Profiles[name]
		if !ok || p.Filesystem == "" || p.Network == "" || p.User == "" {
			return fmt.Errorf("profile %q is incomplete", name)
		}
	}
	for _, key := range []string{"run.filesystem.vmLocal", "run.network.blockCountries"} {
		if _, ok := stringList(f.Tree, key); !ok {
			return fmt.Errorf("tree has no list %s", key)
		}
	}
	name, _ := value(f.Tree, "run.profile").(string)
	p, ok := f.Profiles[name]
	if !ok || value(f.Tree, "run.filesystem.mode") != p.Filesystem ||
		value(f.Tree, "run.network.mode") != p.Network ||
		value(f.Tree, "run.guest.user") != p.User || value(f.Tree, "run.changes.apply") != p.Apply {
		return errors.New("tree and its run.profile disagree")
	}
	if _, ok := value(f.Tree, "vm.profiles.standard").(map[string]any); !ok {
		return errors.New("tree has no vm.profiles.standard")
	}
	for _, row := range f.V1.Overlay {
		if value(f.Tree, row.Key) == nil || row.Value == nil {
			return fmt.Errorf("overlay %q has no key in the tree or no value", row.Key)
		}
	}
	return nil
}

// Profile is the profile of that name.
func (s *Set) Profile(name string) (Profile, bool) {
	p, ok := s.file.Profiles[name]
	return p, ok
}

// Profiles lists the names of all profiles.
func (s *Set) Profiles() []string { return slices.Sorted(maps.Keys(s.file.Profiles)) }

// BundledAgents are the agents that may be enabled.
func (s *Set) BundledAgents() []string { return slices.Clone(s.file.V1.BundledAgents) }

// Protected are the protected file patterns, in groups.
func (s *Set) Protected() []Protected { return slices.Clone(s.file.Protected) }

// Excludes are the files that never enter a workspace. Configuration can add, never remove.
func (s *Set) Excludes() []Exclude { return slices.Clone(s.file.Excludes) }

// BlockedCountries is the default of run.network.blockCountries.
func (s *Set) BlockedCountries() []string {
	list, _ := stringList(s.file.Tree, "run.network.blockCountries")
	return list
}

// StandardMemoryGB is the memory of the standard profile on a machine with that much memory.
func (s *Set) StandardMemoryGB(physicalMemory uint64) int {
	m := s.file.StandardMemory
	share := physicalMemory / 10 * m.TenthsOfPhysical >> 30
	return max(1, int(min(uint64(m.CeilingGB), share)))
}

// Tree is level 1 of the configuration for a machine with that much memory: a new copy, with
// numbers as json.Number. With firstVersion the differences of the first version are on top.
func (s *Set) Tree(physicalMemory uint64, firstVersion bool) map[string]any {
	tree := clone(s.file.Tree).(map[string]any)
	standard := value(tree, "vm.profiles.standard").(map[string]any)
	standard["memory"] = fmt.Sprintf("%dGB", s.StandardMemoryGB(physicalMemory))
	if firstVersion {
		for _, row := range s.file.V1.Overlay {
			replace(tree, row.Key, clone(row.Value))
		}
	}
	return tree
}
