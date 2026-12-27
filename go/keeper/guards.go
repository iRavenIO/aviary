package keeper

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// Exception is a service inside the cluster that the administrator opened for runs: one host by its name and one port.
type Exception struct {
	Host   string `json:"host"`
	Port   int    `json:"port"`
	Reason string `json:"reason"`
}

const (
	maxExceptionReason = 256
	// Behind these ports is a kubelet, and a run gets no way to one.
	kubeletPort, kubeletReadPort = 10250, 10255
	lookupWait                   = 10 * time.Second
)

// alwaysClosed are never opened by an exception, whatever the file says: link-local, which the metadata service of a
// cloud is in, and the metadata addresses that some clouds keep among private ones.
var alwaysClosed = []netip.Prefix{
	netip.MustParsePrefix("169.254.0.0/16"), netip.MustParsePrefix("fe80::/10"), netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("::1/128"), netip.MustParsePrefix("fd00:ec2::254/128"),
}

// checkExceptions looks at the file's exceptions as if nobody had looked before.
func checkExceptions(all []Exception, closed []netip.Prefix) error {
	if len(all) == 0 {
		return nil
	}
	if len(all) > pod.MaxExceptions || len(closed) == 0 {
		return errors.New("keeper: too many exceptions of the cluster, or the addresses that stay closed are not named")
	}
	for _, e := range all {
		name := strings.TrimSuffix(strings.ToLower(e.Host), ".")
		labels := strings.Split(name, ".")
		last := labels[len(labels)-1]
		if len(labels) < 2 || last == "" || last[0] >= '0' && last[0] <= '9' || strings.ContainsAny(name, "*:/ ") ||
			strings.Contains("."+name+".", ".kubernetes.default.") || e.Port < 1 || e.Port > 65535 ||
			e.Port == kubeletPort || e.Port == kubeletReadPort || e.Reason == "" || len(e.Reason) > maxExceptionReason {
			return errors.New("keeper: an exception of the cluster is not one that a run can have")
		}
	}
	return nil
}

// stayClosed are the addresses that no exception of this run opens: those that the file names, the ones that are never
// opened, the keeper itself, the core, and what the policy blocks. A core that cannot be found leaves no run with an
// exception to go on.
func (g *gateway) stayClosed(ctx context.Context, blocked []netip.Prefix) ([]string, error) {
	all := slices.Concat(g.closed, alwaysClosed, blocked)
	if g.ownAddress.IsValid() {
		all = append(all, netip.PrefixFrom(g.ownAddress, g.ownAddress.BitLen()))
	}
	ctx, cancel := context.WithTimeout(ctx, lookupWait)
	defer cancel()
	addrs, err := g.resolve(ctx, g.coreHost)
	if err != nil || len(addrs) == 0 {
		return nil, fmt.Errorf("keeper: the address of the core is not known, so no exception can be opened: %w", err)
	}
	for _, a := range addrs {
		a = a.Unmap().WithZone("")
		all = append(all, netip.PrefixFrom(a, a.BitLen()))
	}
	var out []string
	for _, p := range all {
		out = append(out, netip.PrefixFrom(p.Addr().Unmap(), p.Bits()).Masked().String())
	}
	slices.Sort(out)
	out = slices.Compact(out)
	return out, nil
}

// lookup finds the addresses of a host; an address is itself.
func lookup(ctx context.Context, host string) ([]netip.Addr, error) {
	if a, err := netip.ParseAddr(host); err == nil {
		return []netip.Addr{a}, nil
	}
	return net.DefaultResolver.LookupNetIP(ctx, "ip", host)
}

// sharedNodeRule refuses a run below the level vm whose machine stands on the keeper's node, unless the cluster says that
// the two may share it. Such a machine shares the kernel of its node, so it could reach into the keeper.
func sharedNodeRule(level string, shared bool, own string, machine func() string) func() error {
	return func() error {
		if level == "" || level == "vm" || shared {
			return nil
		}
		refuse := func(message string) error {
			return &run.Error{Code: run.PolicyRefused, Message: message, Details: map[string]any{"key": "sharedNode"}}
		}
		node := machine()
		if node == "" || own == "" {
			return refuse("It is not known whether the machine and its keeper share a node, and below the level vm they must not.")
		}
		if node == own {
			return refuse("The machine and its keeper are on one node, and below the level vm the ClusterPolicy does not allow that (sharedNode).")
		}
		return nil
	}
}

// guardNotes are the records of the start about what the cluster opens for this run.
func (k *Keeper) guardNotes() []run.Record {
	var out []run.Record
	if len(k.cfg.Exceptions) > 0 {
		list := []map[string]any{}
		for _, e := range k.cfg.Exceptions {
			list = append(list, map[string]any{"host": e.Host, "port": int64(e.Port), "reason": e.Reason})
		}
		out = append(out, run.Record{ID: "exceptions", Kind: "system", Summary: "The administrator opened services of the cluster for this run",
			Attrs: map[string]any{"note": "wall", "wall": "exceptions", "exceptions": list}})
	}
	if l := k.cfg.Run.Level; k.cfg.SharedNode && l != "" && l != "vm" {
		out = append(out, run.Record{ID: "shared-node", Kind: "system", Summary: "The machine and its keeper may share a node and its kernel",
			Attrs: map[string]any{"note": "wall", "wall": "shared-node"}})
	}
	return out
}
