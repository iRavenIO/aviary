package packaging

import (
	"bufio"
	"os"
	"strings"
	"testing"
)

// parseUnit reads a systemd unit into section -> key -> values.
func parseUnit(t *testing.T, path string) map[string]map[string][]string {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	out := map[string]map[string][]string{}
	section := ""
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		switch {
		case line == "" || strings.HasPrefix(line, "#"):
		case strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]"):
			section = line[1 : len(line)-1]
			out[section] = map[string][]string{}
		default:
			k, v, ok := strings.Cut(line, "=")
			if !ok || section == "" {
				t.Fatalf("bad unit line %q", line)
			}
			out[section][k] = append(out[section][k], v)
		}
	}
	return out
}

func TestUnit(t *testing.T) {
	u := parseUnit(t, "aviary-guest.service")
	want := map[string]string{
		"Service/ExecStart":      "/usr/local/libexec/aviary-guest",
		"Service/User":           "root",
		"Service/Restart":        "always",
		"Service/Type":           "simple",
		"Service/StandardOutput": "journal+console",
		"Install/WantedBy":       "basic.target",
	}
	for k, v := range want {
		sec, key, _ := strings.Cut(k, "/")
		got := u[sec][key]
		if len(got) != 1 || got[0] != v {
			t.Errorf("%s = %v, want %s", k, got, v)
		}
	}
}

// The guest must not wait for a network: M1 VMs have none.
func TestUnitDoesNotWaitForTheNetwork(t *testing.T) {
	b, err := os.ReadFile("aviary-guest.service")
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"network-online", "network.target", "agentbox"} {
		if strings.Contains(string(b), bad) {
			t.Errorf("unit mentions %s", bad)
		}
	}
}

// systemd-tmpfiles-setup empties /tmp at boot. A guest that starts before it loses the work
// files of growpart and of build steps (seen at the first real boots, 27 November 2026).
func TestUnitStartsAfterTmpIsEmptied(t *testing.T) {
	u := parseUnit(t, "aviary-guest.service")
	after := strings.Join(u["Unit"]["After"], " ")
	if !strings.Contains(after, "systemd-tmpfiles-setup.service") {
		t.Errorf("After = %q, want systemd-tmpfiles-setup.service in it", after)
	}
}
