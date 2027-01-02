package keeper

import (
	"fmt"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/defaults"
	"github.com/iRavenIO/aviary/go/run"
)

const tableOfTheApp = "../../apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin"

func TestARuleCutsACountry(t *testing.T) {
	t.Parallel()
	one := func(from, to, code string) defaults.GeoRange {
		return defaults.GeoRange{First: netip.MustParseAddr(from), Last: netip.MustParseAddr(to), Code: code}
	}
	abroad := []defaults.GeoRange{one("2a00::", "2a00::ffff:ffff:ffff:ffff", "RU"), one("20.0.0.0", "20.0.0.255", "RU"), one("9.0.0.0", "9.0.0.255", "KP")}
	for name, c := range map[string]struct{ rules, want string }{
		"no rule":                {"", "9.0.0.0-9.0.0.255 KP, 20.0.0.0-20.0.0.255 RU, 2a00::-2a00::ffff:ffff:ffff:ffff RU"},
		"in the middle":          {"20.0.0.16/28", "9.0.0.0-9.0.0.255 KP, 20.0.0.0-20.0.0.15 RU, 20.0.0.16-20.0.0.31, 20.0.0.32-20.0.0.255 RU, 2a00::-2a00::ffff:ffff:ffff:ffff RU"},
		"at both ends":           {"20.0.0.0/32 20.0.0.255/32", "9.0.0.0-9.0.0.255 KP, 20.0.0.0-20.0.0.0, 20.0.0.1-20.0.0.254 RU, 20.0.0.255-20.0.0.255, 2a00::-2a00::ffff:ffff:ffff:ffff RU"},
		"all of two":             {"0.0.0.0/0", "0.0.0.0-255.255.255.255, 2a00::-2a00::ffff:ffff:ffff:ffff RU"},
		"all of IPv6 and mapped": {"::/0", "0.0.0.0-255.255.255.255, ::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"},
	} {
		var rules []netip.Prefix
		for _, r := range strings.Fields(c.rules) {
			rules = append(rules, netip.MustParsePrefix(r))
		}
		var got []string
		for _, s := range blockSpans(rules, abroad) {
			got = append(got, strings.TrimSpace(fmt.Sprintf("%s-%s %s", s.from, s.to, s.code)))
		}
		if said := strings.Join(got, ", "); said != c.want {
			t.Errorf("%s:\n%s\nnot\n%s", name, said, c.want)
		}
	}
}

// Each country that a policy closes reaches the injector, which takes the frames only when they are in order.
func TestACountryReachesTheGateway(t *testing.T) {
	t.Parallel()
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) {
		c.ClusterPolicy = forced("acme", "{run: {network: {blockCountries: [RU, KP], blockAddresses: [198.51.100.0/24]}}}")
		c.Countries = CountriesOf(tableOfTheApp)
	})
	b.until(run.Running)
	e := b.h.ends["injector"]
	said, total, parts := map[string]int{}, 0, 0
	read := func() bool { // the helper reads the frames after the keeper has written them
		e.mu.Lock()
		defer e.mu.Unlock()
		said, parts = map[string]int{}, 0
		for _, m := range e.got {
			if m.Type == "block-ranges" {
				parts++
				total = int(m.Body["total"].(float64))
				for _, r := range m.Body["ranges"].([]any) {
					code, _ := r.(map[string]any)["country"].(string)
					said[code]++
				}
			}
		}
		return total > 0 && said["RU"]+said["KP"]+said[""] >= total
	}
	eventually(t, "the injector has every range", read)
	if said["RU"] == 0 || said["KP"] == 0 || said[""] == 0 || said["RU"]+said["KP"]+said[""] != total || parts != (total+pod.MaxBlockRangesPerFrame-1)/pod.MaxBlockRangesPerFrame {
		t.Errorf("the injector is told %v of %d in %d parts", said, total, parts)
	}
}

func TestACountryThatCannotBeClosedRefusesTheRun(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		code  string
		table Countries
		good  bool
	}{
		"closed":        {"KP", CountriesOf(tableOfTheApp), true},
		"no table":      {"KP", nil, false},
		"a lost table":  {"KP", CountriesOf(filepath.Join(t.TempDir(), "none")), false},
		"no such table": {"KP", CountriesOf("countries.go"), false},
	} {
		r, _, err := run.ParseRequest([]byte(request))
		if err != nil {
			t.Fatal(err)
		}
		r.Policy = forced("acme", "{run: {network: {blockCountries: ["+c.code+"]}}}")
		terms, err := settings{most: 90, countries: c.table}.Fold(t.Context(), r)
		if (err == nil) != c.good || err != nil && !strings.Contains(err.Error(), keyCountry) {
			t.Errorf("%s: %v", name, err)
		}
		if codes, _ := terms.Settings[keyCountry].([]string); c.good && !slices.Equal(codes, []string{c.code}) {
			t.Errorf("%s: %v", name, terms.Settings)
		}
	}
	// A policy names no such code. The table of a later month may still lack one that the policy knows.
	if _, err := CountriesOf(tableOfTheApp)([]string{"KP", "QQ"}); err == nil {
		t.Error("a country that the table does not have")
	}
}
