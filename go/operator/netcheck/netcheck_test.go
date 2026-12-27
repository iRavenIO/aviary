package netcheck

import (
	"context"
	"errors"
	"net"
	"strings"
	"testing"
	"time"
)

// answering dials a made-up cluster: open says for each port and round whether it answers.
func answering(open func(port string, round int) bool) func(context.Context, string, string) (net.Conn, error) {
	round := 0
	return func(_ context.Context, _, address string) (net.Conn, error) {
		_, port, _ := net.SplitHostPort(address)
		if port == "9002" {
			round++
		}
		if !open(port, round) {
			return nil, errors.New("closed")
		}
		c, far := net.Pipe()
		far.Close()
		return c, nil
	}
}

func check(open func(port string, round int) bool) error {
	return Check{Host: "x", Dial: answering(open), Rounds: 3, Pause: time.Millisecond, Limit: 300 * time.Millisecond}.Run(context.Background())
}

func TestCheck(t *testing.T) {
	if err := check(func(port string, _ int) bool { return port == "9001" }); err != nil {
		t.Errorf("a cluster that enforces is refused: %v", err)
	}
	if err := check(func(port string, round int) bool { return port == "9001" || round < 4 }); err != nil {
		t.Errorf("the first seconds of a pod count: %v", err)
	}
	for name, closed := range map[string]string{"nothing enforced": "", "no ingress": "9003", "no egress": "9002"} {
		if err := check(func(port string, _ int) bool { return port != closed }); !errors.Is(err, ErrNotEnforced) {
			t.Errorf("%s: %v", name, err)
		}
	}
	// A listener that is down looks closed on every port. That proves nothing.
	if err := check(func(string, int) bool { return false }); err == nil || !strings.Contains(err.Error(), "nothing is proven") {
		t.Errorf("a dead listener passes: %v", err)
	}
	// Right in most rounds is not enforced.
	if err := check(func(port string, round int) bool { return port == "9001" || port == "9002" && round%3 == 0 }); err == nil {
		t.Error("a rule that holds only sometimes passes")
	}
}

func TestListen(t *testing.T) {
	ctx, stop := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- Listen(ctx, "127.0.0.1") }()
	err := Check{Host: "127.0.0.1", Rounds: 1, Pause: 10 * time.Millisecond, Limit: 2 * time.Second}.Run(ctx)
	if !errors.Is(err, ErrNotEnforced) {
		t.Errorf("without a rule all three ports answer: %v", err)
	}
	stop()
	if err := <-done; err != nil {
		t.Error(err)
	}
}

// TestTheLimitCutsARound: the limit ends while a connection is being made. That round says nothing, so the
// answer is what the round before it found.
func TestTheLimitCutsARound(t *testing.T) {
	calls := 0
	err := Check{Host: "x", Rounds: 3, Pause: time.Millisecond, Limit: 200 * time.Millisecond,
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			if calls++; calls > 2 { // the first round: the open port, then a closed one that answers
				<-ctx.Done()
				return nil, ctx.Err()
			}
			c, far := net.Pipe()
			far.Close()
			return c, nil
		}}.Run(context.Background())
	if !errors.Is(err, ErrNotEnforced) {
		t.Errorf("the finding is lost: %v", err)
	}
}
