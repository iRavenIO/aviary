package inject

import (
	"errors"
	"net/netip"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// An exception opens one name and one port inside the cluster and nothing else, whatever the name leads to.
func TestAnExceptionOpensOneServiceAndNoMore(t *testing.T) {
	cluster := wire.BlockRanges{Part: 1, Parts: 1, Total: 2, Ranges: []wire.BlockRange{
		{From: "10.0.0.0", To: "10.255.255.255", Reason: wire.BlockReasonAddress},
		{From: "203.0.113.0", To: "203.0.113.255", Reason: wire.BlockReasonAddress}, // a cluster with public addresses
	}}
	for name, c := range map[string]struct {
		host, port string
		answers    []string
		open       bool
	}{
		"the service":                    {plainHost, "80", []string{"10.43.7.7"}, true},
		"in another spelling":            {"PLAIN" + plainHost[len("plain"):], "80", []string{"10.43.7.7"}, true},
		"with two addresses":             {plainHost, "80", []string{"10.43.7.7", "10.43.7.8"}, true},
		"with an address outside 1918":   {plainHost, "80", []string{"203.0.113.9"}, true},
		"that moved out of the cluster":  {plainHost, "80", []string{"198.51.100.4"}, true},
		"another port":                   {plainHost, "443", []string{"10.43.7.7"}, false},
		"another name":                   {"b." + plainHost, "80", []string{"10.43.7.7"}, false},
		"that leads to the API server":   {plainHost, "80", []string{"10.43.0.1"}, false},
		"that leads there with one":      {plainHost, "80", []string{"10.43.7.7", "10.43.0.1"}, false},
		"that leads to a node":           {plainHost, "80", []string{"10.9.0.4"}, false},
		"that leads to the keeper":       {plainHost, "80", []string{"10.42.0.5"}, false},
		"that leads to its loopback":     {plainHost, "80", []string{"127.0.0.1"}, false},
		"that leads to the metadata":     {plainHost, "80", []string{"169.254.169.254"}, false},
		"the API server written as IPv6": {plainHost, "80", []string{"::ffff:10.43.0.1"}, false},
		"a service written as IPv6":      {plainHost, "80", []string{"64:ff9b::a2b:707"}, false},
		"inside and outside at once":     {plainHost, "80", []string{"198.51.100.4", "10.43.0.1"}, false},
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t, &upstream{}, envOptions{lookup: lookupOf(c.answers...)})
			e.srv.cfg.LocalAddrs = func() ([]netip.Addr, error) { return []netip.Addr{netip.MustParseAddr("10.42.0.5")}, nil }
			cfg := testConfig()
			cfg.BlockRanges, cfg.Exceptions = cluster.Total, []wire.Exception{{Host: plainHost, Port: 80}}
			cfg.Closed = []string{"10.43.0.1/32", "10.9.0.0/24"}
			e.send(cfg)
			e.send(cluster)
			e.send(testStart(wire.ModeAllowlist))
			e.started()
			got, guard, err := e.srv.wayTo(t.Context(), c.host, c.port)
			if c.open != (err == nil) {
				t.Fatalf("%v %v", got, err)
			}
			for _, a := range got {
				if err := guard.Check(a); err != nil {
					t.Errorf("the dial refuses it: %v", err)
				}
			}
			var fe *firewallError
			if err != nil && !errors.Is(err, netcheck.ErrBlocked) && !errors.As(err, &fe) {
				t.Error(err)
			}
		})
	}
}

// The message says what an exception never opens, and names no pattern and no address.
func TestAnExceptionThatIsNoneIsRefused(t *testing.T) {
	closed := []string{"10.43.0.1/32"}
	for name, m := range map[string]wire.InjectorConfig{
		"nothing stays closed":      {Exceptions: []wire.Exception{{Host: "db.team.svc", Port: 80}}},
		"a pattern":                 {Exceptions: []wire.Exception{{Host: "*.team.svc", Port: 80}}, Closed: closed},
		"an address":                {Exceptions: []wire.Exception{{Host: "10.43.7.7", Port: 80}}, Closed: closed},
		"every port":                {Exceptions: []wire.Exception{{Host: "db.team.svc"}}, Closed: closed},
		"a closed that is no range": {Exceptions: []wire.Exception{{Host: "db.team.svc", Port: 80}}, Closed: []string{"10.43.0.1"}},
	} {
		if m.Validate() == nil {
			t.Error(name)
		}
	}
	if err := (wire.InjectorConfig{Exceptions: []wire.Exception{{Host: "db.team.svc", Port: 80}}, Closed: closed}).Validate(); err != nil {
		t.Error(err)
	}
}
