package policy

import (
	"net/netip"
	"slices"
	"strconv"
	"strings"
)

// profile is what run.profile sets: the values of the four keys, and nothing for a key it leaves alone.
type profile struct{ filesystem, network, user, apply string }

func profileOf(name string) (profile, bool) {
	switch name {
	case "strict":
		return profile{"isolated", "allowlist", "agent", "manual"}, true
	case "open-network":
		return profile{"isolated", "open", "agent", "manual"}, true
	case "direct":
		return profile{"direct", "open", "agent", ""}, true
	case "full-access":
		return profile{"direct", "open", "root", ""}, true
	}
	return profile{}, false
}

// settings is the profile as settings.
func (p profile) settings(line int) Value {
	one := func(name, key, value string) Member {
		return Member{Name: name, Value: within(key, textOf(value).at(line)).at(line)}
	}
	run := mapOf(one("filesystem", "mode", p.filesystem), one("network", "mode", p.network), one("guest", "user", p.user))
	if p.apply != "" {
		run.inner.members = append(run.inner.members, one("changes", "apply", p.apply))
	}
	return within("run", run.at(line)).at(line)
}

// The most entries of the lists and maps that have a limit.
const (
	mostAddresses  = 256
	mostCountries  = 250
	mostFolders    = 8
	mostFolderPath = 1024
	mostPorts      = 16
	mostServers    = 32
	lowestMacPort  = 1024
)

// unusable gives the values that no run of this version can start with (the table of section 2 of the
// contract). The paths begin at the settings.
func unusable(settings Value) []Fault {
	c := checker{settings: settings}
	for _, no := range []struct {
		path   string
		refuse func(Value) bool
		want   string
	}{
		{"run.guest.user", func(v Value) bool { return v.kind == Text && !v.isText("agent") }, "only agent is allowed"},
		{"run.profile", func(v Value) bool { return v.isText("full-access") }, "use strict, open-network or direct"},
		{"run.changes.apply", func(v Value) bool { return v.isText("automatic") }, "only manual is allowed"},
		{"run.changes.review", func(v Value) bool { return v.isText("turn-end") }, "only run-end is allowed"},
		{"run.changes.limits", func(v Value) bool { return !v.empty() }, "no member is allowed"},
		{"run.network.quic", func(v Value) bool { return v.isBool(true) }, "only false is allowed"},
		{"run.network.registry.installScripts", func(v Value) bool { return v.isBool(false) }, "only true is allowed"},
		{"run.network.registry.cooldownDays", func(v Value) bool { return v.more(0) }, "only 0 is allowed"},
		{"run.agent.importSettings", func(v Value) bool { return v.isBool(true) }, "only false is allowed"},
		{"security.canaries", func(v Value) bool { return v.isBool(true) }, "only false is allowed"},
		{"security.pauseOnCanary", func(v Value) bool { return v.isBool(true) }, "only false is allowed"},
		{"image.base", func(v Value) bool { return v.kind == Text && !v.isText("ubuntu-24.04") }, "only ubuntu-24.04 is allowed"},
		{"image.users", func(v Value) bool { return !v.empty() }, "only an empty list is allowed"},
	} {
		names := strings.Split(no.path, ".")
		if v := settings.under(names...); no.refuse(v) {
			c.add(KeyPath(names...), v, v.shown()+" is not available in this version; "+no.want)
		}
	}
	for _, agent := range settings.Get("agents").members() {
		enabled := agent.Value.Get("enabled")
		if enabled.isBool(true) && !sameText(agent.Name, "claude-code") && !sameText(agent.Name, "codex") {
			c.add(KeyPath("agents", agent.Name, "enabled"), enabled, "true is not available for this agent; Aviary brings claude-code and codex")
		}
	}
	c.rules("run", "network", "allow")
	c.rules("image", "build", "network", "allow")
	c.list(0, "", c.privateRange, "run", "network", "allowPrivate")
	c.list(mostAddresses, "addresses", c.address, "run", "network", "blockAddresses")
	c.list(mostCountries, "countries", nil, "run", "network", "blockCountries")
	c.folders()
	c.ports()
	c.list(mostServers, "MCP servers", nil, "run", "agent", "mcp", "allow")
	servers := settings.under("mcp", "servers")
	if have := len(servers.members()); have > mostServers {
		c.add(KeyPath("mcp", "servers"), servers, atMost(have, mostServers, "MCP servers"))
	}
	for _, server := range servers.members() {
		if hosts := server.Value.Get("hosts"); len(hosts.items()) > mostServers {
			c.add(KeyPath("mcp", "servers", server.Name, "hosts"), hosts, atMost(len(hosts.items()), mostServers, "hosts"))
		}
	}
	c.network()
	return c.found
}

type checker struct {
	settings Value
	found    []Fault
}

func (c *checker) add(path Path, v Value, reason string) {
	c.found = append(c.found, Fault{Path: path, Line: v.Line(), Reason: reason})
}

// list counts the entries of a list, and gives each text in it to entry, which says what is wrong.
func (c *checker) list(most int, what string, entry func(string) string, names ...string) {
	list, path := c.settings.under(names...), KeyPath(names...)
	if have := len(list.items()); most > 0 && have > most {
		c.add(path, list, atMost(have, most, what))
	}
	if entry == nil {
		return
	}
	for i, item := range list.items() {
		if text, ok := item.Text(); ok {
			if reason := entry(text); reason != "" {
				c.add(path.Index(i), item, quoted(text)+reason)
			}
		}
	}
}

func (c *checker) rules(names ...string) {
	for i, rule := range c.settings.under(names...).items() {
		if protocol := rule.Get("protocol"); protocol.isText("tcp") {
			c.add(KeyPath(names...).Index(i).Key("protocol"), protocol, `"tcp" is not available in this version; only http is allowed`)
		}
	}
}

func privateRanges() [5]netip.Prefix {
	return [5]netip.Prefix{
		netip.PrefixFrom(netip.AddrFrom4([4]byte{10}), 8),
		netip.PrefixFrom(netip.AddrFrom4([4]byte{172, 16}), 12),
		netip.PrefixFrom(netip.AddrFrom4([4]byte{192, 168}), 16),
		netip.PrefixFrom(netip.AddrFrom4([4]byte{100, 64}), 10),
		netip.PrefixFrom(netip.AddrFrom16([16]byte{0xFC}), 7),
	}
}

func (c *checker) privateRange(text string) string {
	have, err := netip.ParsePrefix(text)
	if err != nil {
		return " is no address range"
	}
	for _, private := range privateRanges() {
		if have.Bits() >= private.Bits() && private.Contains(have.Addr()) {
			return ""
		}
	}
	return " is not inside 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 or fc00::/7"
}

func (c *checker) address(text string) string {
	host, _, isRange := strings.Cut(text, "/")
	if strings.Contains(host, "%") {
		return " has a zone; write the address alone"
	}
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return " is no address without a leading zero in a part, and no range of such ones"
	}
	if !isRange {
		return ""
	}
	have, err := netip.ParsePrefix(text)
	if err != nil {
		return " is no address range"
	}
	// The range ::ffff:0:0/96 stands for the addresses of IPv4, which are judged as such. A range that
	// begins or ends in it and goes on outside cannot be judged in one way.
	mapped := netip.PrefixFrom(netip.AddrFrom16([16]byte{10: 0xFF, 11: 0xFF}), 96)
	if (addr.Is6() || addr.Is4In6()) && have.Bits() >= 80 && have.Bits() < 96 && have.Masked().Contains(mapped.Addr()) {
		return " covers a part of ::ffff:0:0/96 with something outside it; write the IPv4 addresses as IPv4"
	}
	return ""
}

// folderStep is a step of the paths of run.filesystem.volumes. It keeps the check linear in their size.
type folderStep struct {
	below map[string]*folderStep
	path  string // the entry that ends here
}

func (c *checker) folders() {
	names := []string{"run", "filesystem", "volumes"}
	c.list(mostFolders, "folders", nil, names...)
	top := &folderStep{}
	for i, item := range c.settings.under(names...).items() {
		text, ok := item.Text()
		if !ok {
			continue
		}
		path := KeyPath(names...).Index(i)
		if len(text) > mostFolderPath {
			c.add(path, item, atMost(len(text), mostFolderPath, "bytes in a path"))
			continue
		}
		at, clash := top, ""
		for _, step := range strings.Split(normal(text), "/") {
			if step == "" {
				continue
			}
			if at.path != "" {
				clash = " lies inside " + quoted(at.path)
				break
			}
			if at.below[step] == nil {
				if at.below == nil {
					at.below = map[string]*folderStep{}
				}
				at.below[step] = &folderStep{}
			}
			at = at.below[step]
		}
		switch {
		case clash != "":
		case at.path != "":
			clash = " stands in the list twice"
		case len(at.below) > 0:
			clash = " has another folder of the list inside it"
		default:
			at.path = text
		}
		if clash != "" {
			c.add(path, item, quoted(text)+clash)
		}
	}
}

func (c *checker) ports() {
	used := map[int]bool{}
	c.list(mostPorts, "ports", func(text string) string {
		parts := strings.Split(text, ":")
		if len(parts) > 2 {
			return " is no port, and no two ports with a colon"
		}
		first := 0
		for i, part := range parts {
			port, err := strconv.Atoi(part)
			if err != nil || strconv.Itoa(port) != part || port < 1 || port > 65535 {
				return " is no port; use 1 to 65535 without a leading zero"
			}
			if i == 0 {
				first = port
			}
		}
		switch {
		case first < lowestMacPort:
			return " uses the port " + strconv.Itoa(first) + " of the Mac; use one from 1024"
		case used[first]:
			return " uses the port " + strconv.Itoa(first) + " of the Mac a second time"
		}
		used[first] = true
		return ""
	}, "run", "ports")
}

// withoutEffect gives the values that mean nothing beside another value of the same section.
func withoutEffect(settings Value) []Fault {
	c := checker{settings: settings}
	run := settings.Get("run")
	name, _ := run.Get("profile").Text()
	given, _ := profileOf(name)
	mode := func(section, ofProfile string) string {
		if own, ok := run.under(section, "mode").Text(); ok {
			return own
		}
		return ofProfile
	}
	if apply := run.under("changes", "apply"); apply.kind != Absent && mode("filesystem", given.filesystem) == "direct" {
		c.add(KeyPath("run", "changes", "apply"), apply, "it has no effect beside the direct mode of the file system")
	}
	if quic := run.under("network", "quic"); quic.kind != Absent {
		if network := mode("network", given.network); network != "" && network != "open" {
			c.add(KeyPath("run", "network", "quic"), quic, "it has no effect beside the network mode "+network)
		}
	}
	vm := settings.Get("vm")
	start, pause := vm.Get("freeSpaceStartGB"), vm.Get("freeSpacePauseGB")
	least, most := 5.0, 2.0
	at, key := pause, "freeSpacePauseGB"
	if number, ok := start.Number(); ok {
		least, at, key = number, start, "freeSpaceStartGB"
	}
	if number, ok := pause.Number(); ok {
		most = number
	}
	if at.kind != Absent && least < most {
		c.add(KeyPath("vm", key), at, "a run starts with less free space than the mark that pauses it")
	}
	for _, names := range [][]string{{"run", "network", "allow"}, {"image", "build", "network", "allow"}} {
		seen := map[string]bool{}
		for i, rule := range settings.under(names...).items() {
			id, ok := rule.Get("id").Text()
			if id = normal(id); ok && seen[id] {
				c.add(KeyPath(names...).Index(i).Key("id"), rule.Get("id"), quoted(id)+" stands in the list twice, and the later rule holds")
			}
			seen[id] = seen[id] || ok
		}
	}
	return slices.Clip(c.found)
}
