// Package netcheck finds out whether a cluster enforces NetworkPolicy. Aviary is not installed where it
// does not: the rule of the cluster is what still holds when a program became root in its machine.
//
// One pod listens on three ports. The rules of the chart leave the first open, close the second at the
// listener, and close the third at the checker. The first proves that the listener is alive and that the
// checker has a network, so a closed port means a rule and not a fault.
package netcheck

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"time"
)

// The three ports.
const (
	OpenPort          = 9001
	ClosedIngressPort = 9002
	ClosedEgressPort  = 9003
)

const greeting = "aviary-netcheck\n"

// Listen answers on the three ports until the context ends.
func Listen(ctx context.Context, host string) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	failed := make(chan error, 3)
	for _, port := range []int{OpenPort, ClosedIngressPort, ClosedEgressPort} {
		l, err := (&net.ListenConfig{}).Listen(ctx, "tcp", net.JoinHostPort(host, strconv.Itoa(port)))
		if err != nil {
			return err
		}
		defer l.Close()
		go func() {
			for {
				c, err := l.Accept()
				if err != nil {
					failed <- err
					return
				}
				_ = c.SetDeadline(time.Now().Add(5 * time.Second))
				_, _ = io.WriteString(c, greeting)
				_ = c.Close()
			}
		}()
	}
	select {
	case <-ctx.Done():
		return nil
	case err := <-failed:
		return err
	}
}

// Check asks the ports of a listener. The zero value of a field takes the usual number.
type Check struct {
	Host string
	// Dial opens a connection. Nil is the usual one.
	Dial func(ctx context.Context, network, address string) (net.Conn, error)
	// Rounds is how many times in a row the answer has to be right. A rule may not hold in the first
	// seconds of a pod, so wrong answers are borne until Limit is over.
	Rounds int
	Pause  time.Duration
	Try    time.Duration
	Limit  time.Duration
}

// ErrNotEnforced says that a connection came through that a rule forbids.
var ErrNotEnforced = errors.New("this cluster does not enforce NetworkPolicy")

// Run gives nil when the open port answered and the two closed ones did not, Rounds times in a row.
func (c Check) Run(ctx context.Context) error {
	if c.Rounds == 0 {
		c.Rounds = 5
	}
	if c.Pause == 0 {
		c.Pause = 2 * time.Second
	}
	if c.Try == 0 {
		c.Try = 3 * time.Second
	}
	if c.Limit == 0 {
		c.Limit = 4 * time.Minute
	}
	if c.Dial == nil {
		c.Dial = (&net.Dialer{}).DialContext
	}
	ctx, cancel := context.WithTimeout(ctx, c.Limit)
	defer cancel()
	// The dialer keeps to the deadline by itself and may see it before ctx.Err does.
	end, _ := ctx.Deadline()
	last := errors.New("nothing was tried")
	for right := 0; right < c.Rounds; {
		switch now := c.once(ctx); {
		case now == nil:
			last = nil
			right++
		case last != nil && (ctx.Err() != nil || !time.Now().Before(end)):
			return last // the limit cut this round, so it says nothing: the one before it counts
		default:
			last = now
			right = 0
		}
		if right == c.Rounds {
			return nil
		}
		select {
		case <-ctx.Done():
			if last == nil {
				last = errors.New("the time was over before the answer was certain")
			}
			return last
		case <-time.After(c.Pause):
		}
	}
	return last
}

func (c Check) once(ctx context.Context) error {
	if !c.answers(ctx, OpenPort) {
		return fmt.Errorf("the listener does not answer on its open port %d, so nothing is proven", OpenPort)
	}
	for _, port := range []int{ClosedIngressPort, ClosedEgressPort} {
		if c.answers(ctx, port) {
			return fmt.Errorf("%w: port %d answered", ErrNotEnforced, port)
		}
	}
	// Once more: a listener that went away in between would look like a rule.
	if !c.answers(ctx, OpenPort) {
		return errors.New("the listener went away, so nothing is proven")
	}
	return nil
}

func (c Check) answers(ctx context.Context, port int) bool {
	ctx, cancel := context.WithTimeout(ctx, c.Try)
	defer cancel()
	conn, err := c.Dial(ctx, "tcp", net.JoinHostPort(c.Host, strconv.Itoa(port)))
	if err != nil {
		return false
	}
	defer conn.Close()
	// A connection alone counts: a rule that lets one be made does not hold.
	return true
}
