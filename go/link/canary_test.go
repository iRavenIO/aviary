package link

import (
	"context"
	"net"
	"testing"
	"time"
)

func TestOnlyARefusedOrEmptyCanaryIsClosed(t *testing.T) {
	t.Parallel()
	listen := func(serve func(net.Conn)) string {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = ln.Close() })
		go func() {
			for {
				c, err := ln.Accept()
				if err != nil {
					return
				}
				serve(c)
			}
		}()
		return ln.Addr().String()
	}
	gone, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_ = gone.Close()
	for name, c := range map[string]struct {
		address string
		closed  bool
	}{
		"an answer": {listen(func(c net.Conn) { _, _ = c.Write([]byte{CanaryByte}); _ = c.Close() }), false},
		"silence":   {listen(func(c net.Conn) { t.Cleanup(func() { _ = c.Close() }) }), false},
		"cut":       {listen(func(c net.Conn) { _ = c.Close() }), true},
		"refused":   {gone.Addr().String(), true},
	} {
		if got := CanaryClosed(context.Background(), c.address); got != c.closed {
			t.Errorf("%s: closed %v", name, got)
		}
	}
}

// The rule comes late: the clock is made, one try is a second apart from the next.
func TestSettleWaitsForALateRule(t *testing.T) {
	t.Parallel()
	for late, want := range map[time.Duration]bool{0: true, time.Second: true, 5 * time.Second: true, 31 * time.Second: false} {
		var passed time.Duration
		pace := Pace{
			Now:   func() time.Time { return time.Unix(0, 0).Add(passed) },
			Sleep: func(_ context.Context, d time.Duration) { passed += d },
		}
		got := pace.Settle(context.Background(), func() bool { return passed >= late })
		if got != want || passed > CanaryWait || got && passed != late+(CanaryTries-1)*CanaryPause {
			t.Errorf("rule after %s: %v at %s", late, got, passed)
		}
	}
	// One open try in between begins the count anew.
	n := 0
	quick := Pace{Sleep: func(context.Context, time.Duration) {}}
	if !quick.Settle(context.Background(), func() bool { n++; return n != 3 }) || n != 6 {
		t.Errorf("%d tries", n)
	}
}
