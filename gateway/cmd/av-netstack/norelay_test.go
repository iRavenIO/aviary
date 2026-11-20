//go:build !aviary_devrelay

package main

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack/netstacktest"
)

// TestWithoutTheTagThereIsNoRelay runs the command as a Release build has
// it: DNS gets no answer and a TCP connection is neither relayed nor reset.
func TestWithoutTheTagThereIsNoRelay(t *testing.T) {
	if relayBuilt {
		t.Fatal("a build without aviary_devrelay says it holds the relay")
	}
	s := startNetstack(t)
	g := netstacktest.NewGuest(t, s.guest)
	if _, err := g.ExchangeUDP(netstack.GatewayIP+":53", dnsQuery(t), 500*time.Millisecond); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("DNS: got %v, want no answer", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 700*time.Millisecond)
	defer cancel()
	if c, err := g.DialTCP(ctx, "10.0.0.1:80"); err == nil {
		_ = c.Close()
		t.Fatal("a TCP connection was made")
	} else if ctx.Err() == nil {
		t.Errorf("TCP ended with %v before the timeout; want the SYN dropped", err)
	}
}
