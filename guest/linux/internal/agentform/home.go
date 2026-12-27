package agentform

import (
	"encoding/json"
	"strings"

	"github.com/iRavenIO/aviary/guest/linux/internal/filejoin"
)

// HomeFile is one file in the agent's home that the guest fills in or joins with what is there,
// instead of replacing it. A file with no entry here is written whole.
type HomeFile struct {
	// Path is below the home.
	Path string `json:"path"`
	// Join says how two versions become one: "json", "jsonAdds" (only keys that are not there yet)
	// or "block" (a marked part of a text).
	Join string `json:"join"`
	// Keys are the keys of a "json" file that are joined deeper than the top level.
	Keys []HomeKey `json:"keys,omitempty"`
	// Block is the name in the marks of a "block".
	Block string `json:"block,omitempty"`
	// Seed is a JSON object the guest writes at a run's start, so that the agent does not ask its
	// first questions. In it {folder} is the folder the agent starts in, and {tail:NAME} the last
	// characters of the variable NAME.
	Seed string `json:"seed,omitempty"`
	// IfVariables and IfArgument are the conditions of the seed: one of the variables is set, and
	// the agent starts with the argument. An empty one is no condition.
	IfVariables []string `json:"ifVariables,omitempty"`
	IfArgument  string   `json:"ifArgument,omitempty"`
}

// HomeKey is filejoin.Key.
type HomeKey struct {
	Name   string `json:"name"`
	Levels int    `json:"levels"`
	Strict bool   `json:"strict,omitempty"`
	// Keep are keys whose value in the file wins over the new one.
	Keep []string `json:"keep,omitempty"`
}

// The most files, keys and levels of a form.
const (
	homeFiles  = 8
	homeKeys   = 8
	homeLevels = 4
	// tail is how many characters of a variable a seed may hold. The variable holds a placeholder,
	// never a secret; the agent keeps the same number of an approved key.
	tail = 20
)

// The largest file that is joined. A larger one is left as it is, never cut.
const (
	jsonLimit = 16 << 20
	textLimit = 1 << 20
)

func validHome(files []HomeFile) bool {
	if len(files) > homeFiles {
		return false
	}
	seen := map[string]bool{}
	for _, f := range files {
		if !relative(f.Path) || seen[f.Path] || !f.valid() {
			return false
		}
		seen[f.Path] = true
	}
	return true
}

func (f HomeFile) valid() bool {
	switch f.Join {
	case "block":
		return f.Block != "" && name.MatchString(f.Block) && f.Seed == "" && len(f.Keys) == 0
	case "json", "jsonAdds":
	default:
		return false
	}
	if f.Block != "" || len(f.Keys) > homeKeys || (f.Join == "jsonAdds" && len(f.Keys) > 0) {
		return false
	}
	for _, key := range f.Keys {
		if key.Name == "" || key.Levels < 1 || key.Levels > homeLevels {
			return false
		}
	}
	var seed map[string]any
	return f.Seed == "" || json.Unmarshal([]byte(f.Seed), &seed) == nil && seed != nil
}

// IsJSON reports whether the file holds JSON, with the person's account in it as a rule.
func (f HomeFile) IsJSON() bool { return f.Join != "block" }

// Limit is the largest file at this path that is joined.
func (f HomeFile) Limit() int64 {
	if f.IsJSON() {
		return jsonLimit
	}
	return textLimit
}

// OnDisk joins data into the file that is there. What the person decided in it stays (Keep).
func (f HomeFile) OnDisk(old, data []byte) ([]byte, error) {
	if f.Join == "block" {
		block := filejoin.Block{Start: "<!-- " + f.Block + " -->", End: "<!-- /" + f.Block + " -->"}
		return block.Join(old, data), nil
	}
	return f.json(true).Join(old, data)
}

// WithSeed joins the seed and the host's file for the same path; the host's keys win.
func (f HomeFile) WithSeed(seed, host []byte) ([]byte, error) {
	if f.Join == "jsonAdds" {
		return f.json(false).Join(host, seed)
	}
	return f.json(false).Join(seed, host)
}

func (f HomeFile) json(keep bool) filejoin.JSON {
	out := filejoin.JSON{KeepOld: f.Join == "jsonAdds"}
	for _, key := range f.Keys {
		next := filejoin.Key{Name: key.Name, Levels: key.Levels, Strict: key.Strict}
		if keep {
			next.Keep = key.Keep
		}
		out.Keys = append(out.Keys, next)
	}
	return out
}

// SeedFor is the seed of a start, false when it has none or its conditions do not hold.
func (f HomeFile) SeedFor(environment map[string]string, folder string, argv []string) ([]byte, bool) {
	if f.Seed == "" || !f.hasVariable(environment) || !f.hasArgument(argv) {
		return nil, false
	}
	var seed any
	if json.Unmarshal([]byte(f.Seed), &seed) != nil {
		return nil, false
	}
	filled, ok := fill(seed, environment, folder)
	if !ok {
		return nil, false
	}
	data, err := json.MarshalIndent(filled, "", "  ")
	if err != nil {
		return nil, false
	}
	return append(data, '\n'), true
}

func (f HomeFile) hasVariable(environment map[string]string) bool {
	for _, variable := range f.IfVariables {
		if _, there := environment[variable]; there {
			return true
		}
	}
	return len(f.IfVariables) == 0
}

func (f HomeFile) hasArgument(argv []string) bool {
	for _, argument := range argv {
		if argument == f.IfArgument {
			return true
		}
	}
	return f.IfArgument == ""
}

// fill puts the values in the place of the placeholders. An entry whose placeholder has no value is
// left out, and so is an object that has nothing else in it.
func fill(value any, environment map[string]string, folder string) (any, bool) {
	switch value := value.(type) {
	case string:
		return fillText(value, environment, folder)
	case []any:
		out := []any{}
		for _, item := range value {
			if filled, ok := fill(item, environment, folder); ok {
				out = append(out, filled)
			}
		}
		return out, true
	case map[string]any:
		out := map[string]any{}
		for key, item := range value {
			name, named := fillText(key, environment, folder)
			filled, ok := fill(item, environment, folder)
			if named && ok {
				out[name] = filled
			}
		}
		return out, len(out) > 0 || len(value) == 0
	}
	return value, true
}

func fillText(text string, environment map[string]string, folder string) (string, bool) {
	if text == "{folder}" {
		return folder, folder != ""
	}
	variable, isTail := strings.CutPrefix(text, "{tail:")
	if !isTail || !strings.HasSuffix(variable, "}") {
		return text, true
	}
	value := environment[strings.TrimSuffix(variable, "}")]
	if len(value) > tail {
		value = value[len(value)-tail:]
	}
	return value, value != ""
}
