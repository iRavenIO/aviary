package session

import (
	"context"
	"errors"
	"io"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/internal/testkeys"
	"github.com/iRavenIO/aviary/go/core/runkey"
)

// The keeper hears the pinned core, and the core only the keeper that the operator named. Nobody else gets a word.
func TestTheCoreAndTheKeeper(t *testing.T) {
	core := func() (*Prover, string) {
		signers, identity := testkeys.New()
		p, err := NewProver(identity, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, signers...) }, nil)
		if err != nil {
			t.Fatal(err)
		}
		return p, identity.Fingerprint()
	}
	right, fingerprint := core()
	other, _ := core()
	// A client has seen the proof of the core. It shows it with its own key.
	thief, _ := core()
	proof, err := right.statement()
	if err != nil {
		t.Fatal(err)
	}
	thief.proof, thief.until = proof, time.Now().Add(time.Hour)

	key, err := NewKey()
	if err != nil {
		t.Fatal(err)
	}
	under, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ln := FromCore(under, key, fingerprint)
	defer func() { _ = ln.Close() }()
	quiet, err := net.Dial("tcp", ln.Addr().String()) // it says nothing and holds nobody up
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = quiet.Close() }()
	came := make(chan struct{}, 10)
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			came <- struct{}{}
			go func() { _, _ = io.Copy(c, c) }()
		}
	}()
	for name, c := range map[string]struct {
		core *Prover
		pin  string
		ok   bool
	}{
		"the core":               {right, PinOf(key.Leaf), true},
		"another core":           {other, PinOf(key.Leaf), false},
		"the proof of the core":  {thief, PinOf(key.Leaf), false},
		"another keeper's place": {right, PinOf(right.own.Leaf), false},
	} {
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		dialed, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		conn, err := c.core.Open(ctx, dialed, c.pin)
		if err == nil {
			_, _ = conn.Write([]byte("x"))
			_, err = io.ReadFull(conn, make([]byte, 1))
			_ = conn.Close()
		}
		if (err == nil) != c.ok {
			t.Errorf("%s: %v", name, err)
		}
		cancel()
	}
	if len(came) != 1 {
		t.Errorf("%d connections got through", len(came))
	}
	_ = ln.Close()
	if _, err := ln.Accept(); !errors.Is(err, net.ErrClosed) {
		t.Error(err)
	}
}
