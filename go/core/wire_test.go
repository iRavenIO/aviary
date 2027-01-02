package core

import (
	"context"
	"crypto/hpke"
	"io"
	"log"
	"net"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

func dial(t *testing.T, c *Core, from intake.Keeper) *intake.Client {
	t.Helper()
	own := must(session.NewKey())
	keepers := func(_ context.Context, pin string) (intake.Keeper, bool, error) {
		return from, pin == session.PinOf(own.Leaf), nil
	}
	server := intake.NewServer(c, must(session.NewProver(c.Identity(), c.SignSession, c.Now)), keepers, log.New(io.Discard, "", 0))
	listener := must(net.Listen("tcp", "127.0.0.1:0"))
	go func() { _ = server.ServeTLS(listener, "", "") }()
	client := intake.NewClient(listener.Addr().String(), own, c.Identity().Fingerprint())
	t.Cleanup(func() { client.Close(); _ = server.Close() })
	return client
}

func TestTheKeysOfARunAreSignedForItsKeeper(t *testing.T) {
	p := newPlace(t)
	p.now.Store(time.Now().UnixMicro()) // the other side of the wire has the clock of the machine
	origin := Origin{Creator: "alice", Created: time.Unix(1, 0), Request: runkey.DigestOfRequest([]byte(`{"program":{}}`))}
	p.options.Origin = func(context.Context, string) (Origin, error) { return origin, nil }
	c := p.open()
	client := dial(t, c, intake.Keeper{Run: runA, Number: 1})
	secret := must(hpke.MLKEM1024P384().GenerateKey()).PublicKey().Bytes()
	request := intake.KeyRequest{Seconds: 3600, Keys: []runkey.Key{{Use: runkey.UseSecret, Alg: runkey.AlgSecret, Public: secret}}}
	if _, err := client.SignKeys(t.Context(), request); !intake.IsCode(err, intake.CodeHello) {
		t.Error("keys were signed for a keeper that nobody knows", err)
	}
	if _, err := client.Hello(t.Context(), intake.Hello{Spool: spool1}); err != nil {
		t.Fatal(err)
	}
	signed, err := client.SignKeys(t.Context(), request)
	if err != nil {
		t.Fatal(err)
	}
	// The client of a run knows the fingerprint and the run, and nothing else.
	identity := must(runkey.ReadIdentity(must(c.Identity().Bytes()), c.Identity().Fingerprint()))
	now := p.options.Now()
	got, err := runkey.Open(signed, runkey.Want{Run: runA, Request: origin.Request, Creator: "alice", Keys: record.KeysOf(identity.Keys...), Now: now, Keeper: 1})
	if err != nil || string(got.Keys[0].Public) != string(secret) || got.Sender != c.sender {
		t.Error(got, err)
	}
	if _, err := runkey.Open(signed, runkey.Want{Run: runB, Keys: record.KeysOf(identity.Keys...), Now: now}); err == nil {
		t.Error("the keys were taken for another run")
	}
	// A run that somebody made without the run API: its keeper gets its keys signed, and nobody seals to them.
	origin.Request = ""
	plain := dial(t, c, intake.Keeper{Run: runB, Number: 1})
	if _, err := plain.Hello(t.Context(), intake.Hello{Spool: spool2}); err != nil {
		t.Fatal(err)
	}
	if signed, err = plain.SignKeys(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	got, err = runkey.Open(signed, runkey.Want{Run: runB, Keys: record.KeysOf(identity.Keys...), Now: p.options.Now()})
	if err != nil || got.Request != "" || got.Creator != "" || len(got.Keys) != 0 {
		t.Error(got, err)
	}
	for name, change := range map[string]func(*intake.KeyRequest){
		"over a day":   func(r *intake.KeyRequest) { r.Seconds = 86401 },
		"far too long": func(r *intake.KeyRequest) { r.Seconds = 1<<53 - 1 },
		"no time":      func(r *intake.KeyRequest) { r.Seconds = 0 },
		"no key":       func(r *intake.KeyRequest) { r.Keys = nil },
		"a cut key": func(r *intake.KeyRequest) {
			r.Keys = []runkey.Key{{Use: "secret", Alg: runkey.AlgSecret, Public: secret[:100]}}
		},
	} {
		wrong := request
		change(&wrong)
		if _, err := client.SignKeys(t.Context(), wrong); !intake.IsCode(err, intake.CodeMalformed) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
