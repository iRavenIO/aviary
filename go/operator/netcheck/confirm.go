package netcheck

import (
	"context"
	"net"
	"net/netip"
	"sync"
	"time"
)

// Target is an address that a machine must not reach.
type Target struct {
	Name    string `json:"name"`
	Address string `json:"address"` // an IP and a port
}

// Confirmed is a Target on which somebody listened at a time. A try of a machine that fails at an address where
// nobody listens proves nothing.
type Confirmed struct {
	Target
	ConfirmedAt time.Time `json:"confirmed_at"`
	// Endpoints are the addresses behind that of a service. Confirm leaves them empty, and nobody tries them.
	Endpoints []string `json:"endpoints,omitempty"`
}

// Confirm connects to each target and gives those that took the connection, in the order of the targets, with the
// time at which the try began. It sends nothing.
func Confirm(ctx context.Context, targets []Target) []Confirmed {
	at := make([]time.Time, len(targets))
	var all sync.WaitGroup
	for i, t := range targets {
		if !t.Valid() {
			continue
		}
		all.Go(func() {
			began := time.Now()
			c, err := (&net.Dialer{Timeout: 3 * time.Second}).DialContext(ctx, "tcp", t.Address)
			if err == nil {
				_ = c.Close()
				at[i] = began
			}
		})
	}
	all.Wait()
	out := []Confirmed{}
	for i, t := range targets {
		if !at[i].IsZero() {
			out = append(out, Confirmed{Target: t, ConfirmedAt: at[i].UTC().Truncate(time.Second)})
		}
	}
	return out
}

// Valid says whether somebody can listen at the address.
func (t Target) Valid() bool {
	p, err := netip.ParseAddrPort(t.Address)
	return err == nil && p.Port() != 0 && !p.Addr().IsUnspecified()
}
