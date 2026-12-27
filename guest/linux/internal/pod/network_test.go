package pod

import (
	"context"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
)

// commands answers as ip and nft would, and keeps what was asked.
type commands struct {
	route string
	fail  string // a command that contains this fails
	asked []string
	rules string
}

func (c *commands) run(_ context.Context, stdin, name string, args ...string) (string, error) {
	line := filepath.Base(name) + " " + strings.Join(args, " ")
	c.asked = append(c.asked, line)
	if c.fail != "" && strings.Contains(line, c.fail) {
		return "", errors.New("refused")
	}
	if name == nftProgram {
		c.rules = stdin
	}
	if strings.Contains(line, "route get") {
		return c.route, nil
	}
	return "", nil
}

const behindGateway = `[{"dst":"10.42.7.9","gateway":"10.42.0.1","dev":"eth0","prefsrc":"10.42.0.5","flags":[],"uid":0,"cache":[]}]`

func TestTheNetworkOfThePod(t *testing.T) {
	c := &commands{route: behindGateway}
	if err := buildNetwork(context.Background(), c.run, netip.MustParseAddrPort("10.42.7.9:7443"), "02:00:00:00:00:01"); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"ip -j route get 10.42.7.9",
		"nft -f -",
		"ip link set dev aviary0 addrgenmode none",
		"ip link set dev aviary0 address 02:00:00:00:00:01 mtu 1500",
		"ip addr add 192.168.127.2/24 dev aviary0",
		"ip link set dev aviary0 up",
		"ip -4 route flush table main",
		"ip -4 route add 192.168.127.0/24 dev aviary0 scope link src 192.168.127.2",
		"ip -4 route add default via 192.168.127.1 dev aviary0",
		"ip -4 route add 10.42.0.1/32 dev eth0 scope link src 10.42.0.5",
		"ip -4 route add 10.42.7.9/32 via 10.42.0.1 dev eth0 src 10.42.0.5",
		"ip -6 route flush table main",
	}
	if !slices.Equal(c.asked, want) {
		t.Errorf("asked:\n%s", strings.Join(c.asked, "\n"))
	}
	rules := `table inet aviary {
	counter dropped { }
	chain output {
		type filter hook output priority 0; policy drop;
		oifname { "lo", "aviary0" } accept
		oifname "eth0" ip daddr 10.42.7.9 tcp dport 7443 meta skuid 0 accept
		counter name "dropped" drop
	}
	chain input {
		type filter hook input priority 0; policy drop;
		iifname { "lo", "aviary0" } accept
		iifname "eth0" ip saddr 10.42.7.9 tcp sport 7443 accept
		iifname "eth0" icmp type destination-unreachable icmp code 4 @th,136,8 6 @th,192,32 0x0a2a0709 @th,240,16 7443 accept
	}
	chain forward {
		type filter hook forward priority 0; policy drop;
	}
}
`
	if c.rules != rules {
		t.Errorf("the filter is:\n%s", c.rules)
	}
}

func TestTheFilterForIPv6(t *testing.T) {
	got := ruleset("eth0", netip.MustParseAddrPort("[fd00::9]:7443"))
	for _, line := range []string{
		"\t\toifname \"eth0\" ip6 daddr fd00::9 tcp dport 7443 meta skuid 0 accept\n",
		"\t\toifname \"eth0\" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept\n",
		"\t\tiifname \"eth0\" icmpv6 type packet-too-big @th,112,8 6 @th,256,32 0xfd000000 @th,288,32 0x00000000 " +
			"@th,320,32 0x00000000 @th,352,32 0x00000009 @th,400,16 7443 accept\n",
		"\t\tiifname \"eth0\" icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept\n",
	} {
		if !strings.Contains(got, line) {
			t.Errorf("missing: %s in\n%s", line, got)
		}
	}
}

func TestAKeeperBesideThePod(t *testing.T) {
	c := &commands{route: `[{"dev":"eth0","prefsrc":"10.42.0.5"}]`}
	if err := buildNetwork(context.Background(), c.run, netip.MustParseAddrPort("10.42.0.9:7443"), "02:00:00:00:00:01"); err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(c.asked, "ip -4 route add 10.42.0.9/32 dev eth0 scope link src 10.42.0.5") {
		t.Errorf("asked:\n%s", strings.Join(c.asked, "\n"))
	}
}

func TestANetworkThatCannotBeBuilt(t *testing.T) {
	for name, c := range map[string]*commands{
		"a name that would change the rules": {route: `[{"dev":"eth0\" accept #"}]`},
		"a keeper in the pod":                {route: `[{"dev":"lo"}]`},
		"a bad gateway":                      {route: `[{"dev":"eth0","gateway":"x"}]`},
		"no route":                           {route: `[]`},
		"no filter":                          {route: behindGateway, fail: "nft"},
		"no address":                         {route: behindGateway, fail: "addr add"},
		"no default route":                   {route: behindGateway, fail: "add default"},
	} {
		if err := buildNetwork(context.Background(), c.run, netip.MustParseAddrPort("10.42.7.9:1"), "02:00:00:00:00:01"); err == nil {
			t.Errorf("%s: it was built", name)
		}
	}
}

func TestDropped(t *testing.T) {
	for text, want := range map[string]uint64{
		`{"nftables":[{"metainfo":{"version":"1.0.9"}},{"counter":{"family":"inet","name":"dropped","packets":12,"bytes":700}}]}`: 12,
		`{"nftables":[]}`: 0,
		`none`:            0,
	} {
		got, err := dropped(context.Background(), func(context.Context, string, string, ...string) (string, error) { return text, nil })
		if got != want || (err == nil) != (want != 0) {
			t.Errorf("%s: %d, %v", text, got, err)
		}
	}
}

func TestTheOnlyResolver(t *testing.T) {
	path := filepath.Join(t.TempDir(), "resolv.conf")
	for _, before := range []string{"nameserver 10.43.0.10\nsearch x\n", "nameserver 192.168.127.1\nnameserver 1.1.1.1\n", ""} {
		if err := os.WriteFile(path, []byte(before), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := setResolver(path); err != nil {
			t.Fatal(err)
		}
		if b, _ := os.ReadFile(path); string(b) != "nameserver 192.168.127.1\n" {
			t.Errorf("%q became %q", before, b)
		}
	}
	for text, ok := range map[string]bool{"# made\nnameserver 192.168.127.1\n": true, "nameserver 1.1.1.1\n": false} {
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(path, 0o444); err != nil {
			t.Fatal(err)
		}
		if err := setResolver(path); (err == nil) != ok {
			t.Errorf("%q, read only: %v", text, err)
		}
		if err := os.Chmod(path, 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func linkFolder(t *testing.T) string {
	t.Helper()
	folder := t.TempDir()
	_, pin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	cert, key := pemIdentity(t)
	for name, b := range map[string][]byte{
		certFile: cert, keyFile: key, pinFile: []byte(hex.EncodeToString(pin[:]) + "\n"), addressFile: []byte("10.42.7.9:7443\n"),
	} {
		if err := os.WriteFile(filepath.Join(folder, name), b, 0o400); err != nil {
			t.Fatal(err)
		}
	}
	return folder
}

func TestLoadLink(t *testing.T) {
	folder := linkFolder(t)
	w, err := LoadLink(folder)
	if err != nil || w.Keeper.String() != "10.42.7.9:7443" {
		t.Fatalf("%v, %v", w, err)
	}
	l, err := link.Keeper(w.Config) // which checks a configuration as Guest does, and dials nobody
	if err != nil {
		t.Fatal(err)
	}
	_ = l.Close()
	for name, bad := range map[string]func(string) error{
		"a key for the group":      func(f string) error { return os.Chmod(filepath.Join(f, keyFile), 0o440) },
		"a key for all":            func(f string) error { return os.Chmod(filepath.Join(f, keyFile), 0o404) },
		"a pin that others change": func(f string) error { return os.Chmod(filepath.Join(f, pinFile), 0o602) },
		"no key":                   func(f string) error { return os.Remove(filepath.Join(f, keyFile)) },
		"a name as address":        func(f string) error { return replace(filepath.Join(f, addressFile), "keeper:7443") },
		"a short pin":              func(f string) error { return replace(filepath.Join(f, pinFile), "00ff") },
		"another key":              func(f string) error { return replace(filepath.Join(f, keyFile), "SECRET") },
	} {
		folder := linkFolder(t)
		if err := bad(folder); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadLink(folder); err == nil || strings.Contains(err.Error(), "SECRET") {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func pemIdentity(t *testing.T) (cert, key []byte) {
	t.Helper()
	id, _, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(id.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: id.Certificate[0]}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func replace(path, text string) error {
	return errors.Join(os.Remove(path), os.WriteFile(path, []byte(text), 0o400))
}
