package agent

import (
	"context"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

const testAccessID = "0123456789abcdef0123456789abcdef"

// forwardAsync runs forwardAccess and returns its result on a channel.
func forwardAsync(a *Agent, ctx context.Context, req proto.AccessRequest) chan bool {
	out := make(chan bool, 1)
	go func() { out <- a.forwardAccess(ctx, req).Allowed }()
	return out
}

func TestAccessRequestIsForwardedAndAnswered(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	req := proto.AccessRequest{ID: testAccessID, Kind: "host", Target: "example.com", Port: 443}
	got := forwardAsync(f.agent, context.Background(), req)
	if m, ok := h.next().(proto.AccessRequest); !ok || m != req {
		t.Fatalf("host got %#v", m)
	}
	h.send(proto.AccessAnswer{ID: testAccessID, Allowed: true})
	select {
	case allowed := <-got:
		if !allowed {
			t.Fatal("denied")
		}
	case <-time.After(wait):
		t.Fatal("no answer")
	}
}

// Negative: an answer for another id is dropped and does not answer the
// request; a repeat after the answer is dropped too, and the connection
// stays open.
func TestAccessAnswerForAnotherIDIsDropped(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	got := forwardAsync(f.agent, ctx, proto.AccessRequest{ID: testAccessID, Kind: "host", Target: "example.com"})
	if _, ok := h.next().(proto.AccessRequest); !ok {
		t.Fatal("no request")
	}
	h.send(proto.AccessAnswer{ID: "other", Allowed: true})
	// Any answer shows the connection still serves (next fails when it
	// ends).
	h.send(proto.Flush{Token: "t1"})
	h.next()
	select {
	case <-got:
		t.Fatal("answered by another id")
	default:
	}
	h.send(proto.AccessAnswer{ID: testAccessID, Allowed: false})
	if allowed := <-got; allowed {
		t.Fatal("allowed")
	}
	h.send(proto.AccessAnswer{ID: testAccessID, Allowed: true})
	// Any answer shows the connection still serves (next fails when it
	// ends).
	h.send(proto.Flush{Token: "t2"})
	h.next()
}

// Negative: no answer before the context ends is false, and the wait is
// dropped; a second request with an id that waits is false at once.
func TestAccessRequestWithoutAnswerIsDenied(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	ctx, cancel := context.WithCancel(context.Background())
	req := proto.AccessRequest{ID: testAccessID, Kind: "host", Target: "example.com"}
	got := forwardAsync(f.agent, ctx, req)
	h.next()
	if f.agent.forwardAccess(context.Background(), req).Allowed {
		t.Fatal("a second wait on one id was allowed")
	}
	cancel()
	if allowed := <-got; allowed {
		t.Fatal("allowed without an answer")
	}
	f.agent.accessMu.Lock()
	n := len(f.agent.accessWaits)
	f.agent.accessMu.Unlock()
	if n != 0 {
		t.Fatalf("%d waits left", n)
	}
}

// The grant of an answer reaches the runner unchanged (stage R).
func TestAccessAnswerCarriesTheGrant(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	req := proto.AccessRequest{ID: testAccessID, Kind: proto.AccessKindRoot, Target: proto.AccessTargetRoot}
	got := make(chan proto.AccessAnswer, 1)
	go func() { got <- f.agent.forwardAccess(context.Background(), req) }()
	if m, ok := h.next().(proto.AccessRequest); !ok || m != req {
		t.Fatalf("host got %#v", m)
	}
	h.send(proto.AccessAnswer{ID: testAccessID, Allowed: true, Grant: proto.AccessGrantSession})
	select {
	case ans := <-got:
		if !ans.Allowed || ans.Grant != proto.AccessGrantSession {
			t.Fatalf("answer %#v", ans)
		}
	case <-time.After(wait):
		t.Fatal("no answer")
	}
}
