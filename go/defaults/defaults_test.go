package defaults

import (
	"encoding/json"
	"os"
	"reflect"
	"strings"
	"testing"
	"testing/fstest"
)

const root = "../../"

func files(t *testing.T) fstest.MapFS {
	t.Helper()
	out := fstest.MapFS{}
	for name, path := range map[string]string{
		DefaultsFile: "shared/defaults/defaults.json",
		RulesFile:    "apps/Aviary/Resources/built-in-rules/rules.json",
		GeoFile:      "apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin",
	} {
		data, err := os.ReadFile(root + path)
		if err != nil {
			t.Fatal(err)
		}
		out[name] = &fstest.MapFile{Data: data}
	}
	return out
}

// plain turns a value into what encoding/json would read it as, so two of them compare.
func plain(t *testing.T, v any) any {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	var out any
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestSameAsSwift(t *testing.T) {
	set, err := Load(files(t))
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(root + "tests/fixtures/defaults-vectors/built-in.json")
	if err != nil {
		t.Fatal(err)
	}
	var want map[string]any
	if err := json.Unmarshal(data, &want); err != nil {
		t.Fatal(err)
	}
	same := func(name string, got any) {
		t.Helper()
		if g := plain(t, got); !reflect.DeepEqual(g, want[name]) {
			t.Errorf("%s: Go %v, Swift %v", name, g, want[name])
		}
	}

	var trees []any
	for _, gib := range []uint64{8, 16, 64} {
		memory := gib << 30
		trees = append(trees, map[string]any{
			"physicalMemory": memory,
			"builtIn":        set.Tree(memory, false),
			"v1":             set.Tree(memory, true),
		})
	}
	same("trees", trees)
	profiles := map[string]any{}
	for _, name := range set.Profiles() {
		p, _ := set.Profile(name)
		keys := map[string]string{
			"run.filesystem.mode": p.Filesystem, "run.network.mode": p.Network, "run.guest.user": p.User,
		}
		if p.Apply != "" {
			keys["run.changes.apply"] = p.Apply
		}
		profiles[name] = keys
	}
	same("profiles", profiles)
	same("bundledAgents", set.BundledAgents())
	var protected, excludes []any
	for _, group := range set.Protected() {
		for _, pattern := range group.Patterns {
			protected = append(protected, []any{pattern, group.Group, group.DirectMountOnly})
		}
	}
	same("protected", protected)
	for _, e := range set.Excludes() {
		excludes = append(excludes, []any{e.Pattern, append([]string{}, e.Exceptions...), e.OnlyWithAuthToken})
	}
	same("excludes", excludes)

	var lookups, ranges []any
	for _, address := range []string{"1.1.1.1", "8.8.8.8", "10.0.0.1", "2001:4860:4860::8888", "::ffff:8.8.4.4"} {
		lookups = append(lookups, []string{address, set.Geo.Country(address)})
	}
	for _, r := range set.Geo.Ranges(set.BlockedCountries()) {
		ranges = append(ranges, []string{r.First.String(), r.Last.String(), r.Code})
	}
	same("geo", map[string]any{
		"label": set.Geo.Label, "codes": set.Geo.Codes, "lookups": lookups, "blockedRanges": ranges,
	})
}

func TestDamagedFilesStopTheLoad(t *testing.T) {
	cases := map[string]func(fstest.MapFS){
		"no defaults":   func(f fstest.MapFS) { delete(f, DefaultsFile) },
		"no rules":      func(f fstest.MapFS) { delete(f, RulesFile) },
		"no table":      func(f fstest.MapFS) { delete(f, GeoFile) },
		"empty rules":   func(f fstest.MapFS) { f[RulesFile].Data = []byte(`{}`) },
		"rule no host":  func(f fstest.MapFS) { f[RulesFile].Data = []byte(`{"a":[{"id":"a"}]}`) },
		"cut table":     func(f fstest.MapFS) { f[GeoFile].Data = f[GeoFile].Data[:len(f[GeoFile].Data)-1] },
		"longer table":  func(f fstest.MapFS) { f[GeoFile].Data = append(f[GeoFile].Data, 0) },
		"cut defaults":  func(f fstest.MapFS) { f[DefaultsFile].Data = f[DefaultsFile].Data[:100] },
		"empty object":  func(f fstest.MapFS) { f[DefaultsFile].Data = []byte(`{}`) },
		"two values":    func(f fstest.MapFS) { f[DefaultsFile].Data = append(f[DefaultsFile].Data, '{', '}') },
		"no excludes":   swap(`"excludes": [`, `"excluded": [`),
		"other profile": swap(`"profile": "open-network"`, `"profile": "strict"`),
		"unknown land":  swap(`"KP"`, `"QQ"`),
	}
	for name, damage := range cases {
		f := files(t)
		damage(f)
		if _, err := Load(f); err == nil {
			t.Errorf("%s: loaded", name)
		}
	}
}

func swap(from, to string) func(fstest.MapFS) {
	return func(f fstest.MapFS) {
		f[DefaultsFile].Data = []byte(strings.Replace(string(f[DefaultsFile].Data), from, to, 1))
	}
}
