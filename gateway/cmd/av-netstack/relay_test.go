//go:build aviary_devrelay

package main

import (
	"context"
	"testing"
	"time"

	"github.com/miekg/dns"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
)

// TestWithTheTagTheRelayAnswers runs the command as a Debug build has it,
// with the real guard and resolver and no network: a query for localhost is
// answered, without the loopback address, and a TCP connection to a private
// address is reset at once instead of dropped.
func TestWithTheTagTheRelayAnswers(t *testing.T) {
	if !relayBuilt {
		t.Fatal("a build with aviary_devrelay says it has no relay")
	}
	s := startNetstack(t)
	g := netstacktest.NewGuest(t, s.guest)
	raw, err := g.ExchangeUDP(netstack.GatewayIP+":53", dnsQuery(t), 5*time.Second)
	if err != nil {
		t.Fatalf("DNS: %v", err)
	}
	reply := new(dns.Msg)
	if err := reply.Unpack(raw); err != nil {
		t.Fatal(err)
	}
	for _, rr := range reply.Answer {
		if a, ok := rr.(*dns.A); ok && a.A.IsLoopback() {
			t.Errorf("the answer holds the loopback address %s", a.A)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if c, err := g.DialTCP(ctx, "10.0.0.1:80"); err == nil {
		_ = c.Close()
		t.Fatal("a TCP connection to 10.0.0.1 was made")
	} else if ctx.Err() != nil {
		t.Fatal("the connection to 10.0.0.1 was not reset; the relay did not answer")
	}
}
