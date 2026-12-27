package link

import (
	"context"
	"net"
	"time"
)

// The canary is a port of the keeper that only the rule of the network closes. It answers a connection with one byte.
// A pod whose rule comes late waits on it before it tries what must be closed.
const (
	CanaryByte = 1
	// CanaryTries is how many closed tries in a row prove the rule.
	CanaryTries   = 3
	CanaryPause   = time.Second
	CanaryTryWait = time.Second
	// CanaryWait is the longest that a pod waits for its rule.
	CanaryWait = 30 * time.Second
)

// CanaryClosed tries the canary once. A connection that stays silent counts as neither, so it is not closed.
func CanaryClosed(ctx context.Context, address string) bool {
	d := net.Dialer{Timeout: CanaryTryWait}
	c, err := d.DialContext(ctx, "tcp", address)
	if err != nil {
		return ctx.Err() == nil
	}
	defer func() { _ = c.Close() }()
	_ = c.SetDeadline(time.Now().Add(CanaryTryWait))
	n, err := c.Read(make([]byte, 1))
	silent, ok := err.(net.Error)
	return n == 0 && err != nil && (!ok || !silent.Timeout()) && ctx.Err() == nil
}

// Pace is the clock of Settle. A member that is nil is the real one.
type Pace struct {
	Now   func() time.Time
	Sleep func(context.Context, time.Duration)
}

// Settle tries until CanaryTries in a row were closed. It gives false when CanaryWait is over first, or ctx ends.
func (p Pace) Settle(ctx context.Context, closed func() bool) bool {
	if p.Now == nil {
		p.Now = time.Now
	}
	if p.Sleep == nil {
		p.Sleep = func(ctx context.Context, d time.Duration) {
			select {
			case <-time.After(d):
			case <-ctx.Done():
			}
		}
	}
	begun := p.Now()
	for good := 0; ctx.Err() == nil; p.Sleep(ctx, CanaryPause) {
		if good++; !closed() {
			good = 0
		}
		if good == CanaryTries {
			return ctx.Err() == nil
		}
		if p.Now().Sub(begun) >= CanaryWait {
			break
		}
	}
	return false
}
