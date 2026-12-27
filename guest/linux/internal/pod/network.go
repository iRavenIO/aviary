package pod

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"strings"
)

// The program's network. The addresses are those av-netstack expects (gateway/internal/netstack).
const (
	deviceName = "aviary0"
	guestIP    = "192.168.127.2"
	gatewayIP  = "192.168.127.1"
	deviceMTU  = 1500
)

// The programs an image must have, by path: nothing is searched for with root's rights.
const (
	ipProgram  = "/usr/sbin/ip"
	nftProgram = "/usr/sbin/nft"
)

// commandRunner runs a program of the image as root and gives its output.
type commandRunner func(ctx context.Context, stdin, name string, args ...string) (string, error)

// route is what the kernel does with a packet to the keeper.
type route struct {
	Gateway string `json:"gateway"`
	Dev     string `json:"dev"`
	Source  string `json:"prefsrc"`
}

// keeperRoute asks the kernel how it reaches the keeper before anything is changed.
func keeperRoute(ctx context.Context, run commandRunner, keeper netip.Addr) (route, error) {
	out, err := run(ctx, "", ipProgram, "-j", "route", "get", keeper.String())
	if err != nil {
		return route{}, err
	}
	var all []route
	if err := json.Unmarshal([]byte(out), &all); err != nil || len(all) != 1 {
		return route{}, errors.New("the way to the keeper cannot be read")
	}
	r := all[0]
	if !interfaceName(r.Dev) || r.Dev == "lo" || r.Dev == deviceName {
		return route{}, errors.New("the keeper is not behind the pod's interface")
	}
	for _, a := range []string{r.Gateway, r.Source} {
		if _, err := netip.ParseAddr(a); a != "" && err != nil {
			return route{}, errors.New("the way to the keeper has a bad address")
		}
	}
	return r, nil
}

// interfaceName says whether a name can stand in a ruleset as it is.
func interfaceName(s string) bool {
	return s != "" && len(s) < 16 && strings.Trim(s, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-") == ""
}

// ruleset is the pod's own filter, its second wall. On the pod's interface only packets between the guest
// program and its keeper pass. The rule names the user 0, since the program is another and could reach the
// keeper's port otherwise. All that is refused on the way out is counted.
//
// It uses no connection tracking, which a small kernel may lack. The kernel itself sends a few packets of a
// closed connection for nobody. They are refused and counted too, so the count is a little too high at times.
func ruleset(uplink string, keeper netip.AddrPort) string {
	family, neighbours := "ip", ""
	if keeper.Addr().Is6() {
		// IPv6 finds the address of a neighbour with ICMP, which passes a filter. ARP does not.
		family = "ip6"
		neighbours = fmt.Sprintf("%%s %q icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept\n", uplink)
	}
	peer := func(key, direction, side string) string {
		return fmt.Sprintf("%s %q %s %s %s tcp %s %d", key, uplink, family, direction, keeper.Addr(), side, keeper.Port())
	}
	nd := func(key string) string {
		if neighbours == "" {
			return ""
		}
		return "\t\t" + fmt.Sprintf(neighbours, key)
	}
	return "table inet aviary {\n" +
		"\tcounter dropped { }\n" +
		"\tchain output {\n" +
		"\t\ttype filter hook output priority 0; policy drop;\n" +
		"\t\toifname { \"lo\", \"" + deviceName + "\" } accept\n" +
		"\t\t" + peer("oifname", "daddr", "dport") + " meta skuid 0 accept\n" +
		nd("oifname") +
		"\t\tcounter name \"dropped\" drop\n" +
		"\t}\n" +
		"\tchain input {\n" +
		"\t\ttype filter hook input priority 0; policy drop;\n" +
		"\t\tiifname { \"lo\", \"" + deviceName + "\" } accept\n" +
		"\t\t" + peer("iifname", "saddr", "sport") + " accept\n" +
		"\t\t" + tooBig(uplink, keeper) + "\n" +
		nd("iifname") +
		"\t}\n" +
		"\tchain forward {\n" +
		"\t\ttype filter hook forward priority 0; policy drop;\n" +
		"\t}\n" +
		"}\n"
}

// tooBig lets in the one message without which a link stands and carries nothing: a router on the way says that a
// packet was too long for it. It can come from any address, so the rule looks at the packet that the message
// quotes: TCP to the keeper. The numbers count bits from the start of the ICMP message, whose first 64 are its
// head; the quoted head of IPv4 has 160 bits without options, that of IPv6 320.
func tooBig(uplink string, keeper netip.AddrPort) string {
	b := keeper.Addr().AsSlice()
	rule := fmt.Sprintf("iifname %q icmp type destination-unreachable icmp code 4 @th,136,8 6 @th,192,32 0x%x", uplink, b)
	port := 240
	if keeper.Addr().Is6() {
		// In four parts, since not every version of nft takes 128 bits here.
		rule = fmt.Sprintf("iifname %q icmpv6 type packet-too-big @th,112,8 6", uplink)
		for i := range 4 {
			rule += fmt.Sprintf(" @th,%d,32 0x%x", 256+32*i, b[4*i:4*i+4])
		}
		port = 400
	}
	return fmt.Sprintf("%s @th,%d,16 %d accept", rule, port, keeper.Port())
}

// buildNetwork loads the filter and then makes the device the only way out. The device is there already. On
// an error the network may be half built: nothing is started then.
func buildNetwork(ctx context.Context, run commandRunner, keeper netip.AddrPort, mac string) error {
	r, err := keeperRoute(ctx, run, keeper.Addr())
	if err != nil {
		return err
	}
	if _, err := run(ctx, ruleset(r.Dev, keeper), nftProgram, "-f", "-"); err != nil {
		return fmt.Errorf("the packet filter: %w", err)
	}
	ip := func(args ...string) error {
		_, err := run(ctx, "", ipProgram, args...)
		return err
	}
	// The gateway takes no IPv6. Without an address the program sees that at once. Not every kernel has it.
	_ = ip("link", "set", "dev", deviceName, "addrgenmode", "none")
	steps := [][]string{
		{"link", "set", "dev", deviceName, "address", mac, "mtu", fmt.Sprint(deviceMTU)},
		{"addr", "add", guestIP + "/24", "dev", deviceName},
		{"link", "set", "dev", deviceName, "up"},
		// Every way past the device goes, also the one to the pod's own neighbours. So a program that
		// tries one of them is seen by the gateway, which records it.
		{"-4", "route", "flush", "table", "main"},
		{"-4", "route", "add", "192.168.127.0/24", "dev", deviceName, "scope", "link", "src", guestIP},
		{"-4", "route", "add", "default", "via", gatewayIP, "dev", deviceName},
	}
	if keeper.Addr().Is4() {
		steps = append(steps, keeperSteps(r, keeper.Addr())...)
		// The filter refuses IPv6 on the pod's interface anyway.
		defer func() { _ = ip("-6", "route", "flush", "table", "main") }()
	}
	for _, s := range steps {
		if err := ip(s...); err != nil {
			return fmt.Errorf("the network device or its routes: %w", err)
		}
	}
	return nil
}

func keeperSteps(r route, keeper netip.Addr) [][]string {
	own := func(args ...string) []string {
		if r.Source != "" {
			args = append(args, "src", r.Source)
		}
		return append([]string{"-4", "route", "add"}, args...)
	}
	if r.Gateway == "" {
		return [][]string{own(keeper.String()+"/32", "dev", r.Dev, "scope", "link")}
	}
	var steps [][]string
	if r.Gateway != keeper.String() {
		steps = append(steps, own(r.Gateway+"/32", "dev", r.Dev, "scope", "link"))
	}
	return append(steps, own(keeper.String()+"/32", "via", r.Gateway, "dev", r.Dev))
}

// dropped reads the filter's counter.
func dropped(ctx context.Context, run commandRunner) (uint64, error) {
	out, err := run(ctx, "", nftProgram, "-j", "list", "counter", "inet", "aviary", "dropped")
	if err != nil {
		return 0, err
	}
	var all struct {
		Nftables []struct {
			Counter *struct {
				Packets uint64 `json:"packets"`
			} `json:"counter"`
		} `json:"nftables"`
	}
	if err := json.Unmarshal([]byte(out), &all); err != nil {
		return 0, errors.New("the counter cannot be read")
	}
	for _, one := range all.Nftables {
		if one.Counter != nil {
			return one.Counter.Packets, nil
		}
	}
	return 0, errors.New("there is no counter")
}

// setResolver makes the gateway the only resolver. Kubernetes mounts the file, at times read only, with what
// the pod's dnsConfig says: then that must be right already.
func setResolver(path string) error {
	const want = "nameserver " + gatewayIP + "\n"
	b, err := os.ReadFile(path)
	if err == nil && onlyResolver(string(b)) {
		return nil
	}
	if err := os.WriteFile(path, []byte(want), 0o644); err != nil {
		return fmt.Errorf("the resolver is not the gateway: %w", err)
	}
	return nil
}

func onlyResolver(text string) bool {
	found := false
	for line := range strings.Lines(text) {
		f := strings.Fields(line)
		if len(f) == 0 || strings.HasPrefix(f[0], "#") || strings.HasPrefix(f[0], ";") {
			continue
		}
		if len(f) != 2 || f[0] != "nameserver" || f[1] != gatewayIP {
			return false
		}
		found = true
	}
	return found
}
