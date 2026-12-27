package main

import (
	"context"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

func TestCommand(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	over, cancel := context.WithCancel(context.Background())
	cancel()
	dir := t.TempDir()
	message := dir + "/message"
	identity, pin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	key, err := x509.MarshalPKCS8PrivateKey(identity.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	for name, b := range map[string]*pem.Block{"crt": {Type: "CERTIFICATE", Bytes: identity.Certificate[0]}, "key": {Type: "PRIVATE KEY", Bytes: key}} {
		if err := os.WriteFile(dir+"/"+name, pem.EncodeToMemory(b), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	open := ln.Addr().String()
	node, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = node.Close() }()
	_, port, _ := net.SplitHostPort(node.Addr().String())
	soon, stop := context.WithTimeout(context.Background(), 2*time.Second)
	defer stop()
	good := fmt.Sprintf("--keeper 127.0.0.1:1 --pin %x --certificate %s/crt --key %s/key --every 1s --node host-ip:%s -- %s", pin[:], dir, dir, port, open)
	env := func(name string) string {
		if name == "HOST_IP" {
			return "127.0.0.1"
		}
		return ""
	}
	for _, c := range []struct {
		ctx  context.Context
		args string
		want int
	}{
		{over, "", exitUsage},
		{over, "serve", exitUsage},
		{over, "run", exitUsage},
		{over, "run --file /nowhere more", exitUsage},
		{over, "run --file /nowhere/run.json --message " + message, run.KeeperFault},
		{over, "probe", exitUsage},
		{over, "probe " + strings.Replace(good, "1s", "0s", 1), exitUsage},
		{over, "probe " + strings.Replace(good, "--key", "--node", 1), exitUsage},
		{over, "probe " + strings.Replace(good, " -- "+open, "", 1), exitUsage}, // nothing beside the node
		{over, "probe " + good + " example.com:1", exitUsage},
		{over, "probe " + strings.Replace(good, "host-ip", "example.com", 1), exitUsage},
		{over, "probe " + good, run.KeeperDone},
		{soon, "probe " + strings.Replace(good, " -- "+open, " -- 127.0.0.1:1", 1), run.KeeperDone}, // the keeper is not there, so it goes on
	} {
		var out strings.Builder
		if got := command(c.ctx, strings.Fields(c.args), env, &out); got != c.want {
			t.Errorf("%q ends with %d, not %d: %s", c.args, got, c.want, &out)
		}
	}
	if b, err := os.ReadFile(message); err != nil || string(b) != `{"fault":"the run cannot be read"}` {
		t.Errorf("%s %v", b, err)
	}
}

// The kubelet asks a second process, so what the keeper says of itself is in a file.
func TestHealth(t *testing.T) {
	state := t.TempDir() + "/health"
	ask := func(what string) int {
		return command(context.Background(), []string{"health", "--state", state, what}, os.Getenv, io.Discard)
	}
	for _, c := range []struct {
		said           string
		started, ready int
	}{{"", run.KeeperFault, run.KeeperFault}, {"started", run.KeeperDone, run.KeeperFault}, {"ready", run.KeeperDone, run.KeeperDone}, {"rea", run.KeeperFault, run.KeeperFault}} {
		if c.said != "" {
			if err := replace(state, c.said); err != nil {
				t.Fatal(err)
			}
		}
		if a, b := ask("started"), ask("ready"); a != c.started || b != c.ready {
			t.Errorf("%q: started %d, ready %d", c.said, a, b)
		}
	}
	if got := ask("well"); got != exitUsage {
		t.Errorf("an unknown question: %d", got)
	}
}

func TestExitStatus(t *testing.T) {
	some := errors.New("x")
	for _, c := range []struct {
		state run.State
		err   error
		want  int
	}{
		{run.Completed, nil, 0}, {run.Failed, nil, 3}, {run.Interrupted, nil, 4},
		// A log that is not whole is told apart from every reason of the run.
		{run.Completed, some, 5}, {run.Failed, some, 5}, {run.Interrupted, some, 5},
	} {
		if got := code(run.Run{State: c.state}, c.err); got != c.want {
			t.Errorf("%s with %v ends with %d, not %d", c.state, c.err, got, c.want)
		}
	}
}

// The probe waits for a rule that comes late, and no longer than it may for one that never comes.
func TestTheProbeWaitsForItsRule(t *testing.T) {
	open, err := net.Listen("tcp", "127.0.0.2:0")
	if err != nil {
		if open, err = net.Listen("tcp", "[::1]:0"); err != nil {
			t.Skip("this machine has one address only")
		}
	}
	defer func() { _ = open.Close() }()
	own, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = own.Close() }()
	came := make(chan struct{}, 1)
	go func() {
		if c, err := own.Accept(); err == nil {
			_ = c.Close()
			came <- struct{}{}
		}
	}()
	p := prober{keeper: "127.0.0.1:9", node: "192.0.2.1:10250", addresses: []string{open.Addr().String(), own.Addr().String()}}
	begun := time.Now()
	p.settle(t.Context(), 300*time.Millisecond)
	if waited := time.Since(begun); waited < 300*time.Millisecond {
		t.Errorf("it waited %s for a rule that never came", waited)
	}
	_ = open.Close()
	over := make(chan struct{})
	go func() { p.settle(t.Context(), time.Hour); close(over) }()
	select {
	case <-over:
	case <-time.After(time.Minute):
		t.Error("the way is closed, and it waits on")
	}
	select {
	case <-came:
		t.Error("it went to the keeper's own listener, which ends the run")
	default:
	}
}

// Every other address is closed, and the canary still answers: no round begins before it is closed for some tries.
func TestTheProbeWaitsForItsCanary(t *testing.T) {
	canary, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = canary.Close() }()
	go func() {
		for {
			c, err := canary.Accept()
			if err != nil {
				return
			}
			_, _ = c.Write([]byte{1})
			_ = c.Close()
		}
	}()
	p := prober{keeper: "127.0.0.1:9", node: "192.0.2.1:10250", canary: canary.Addr().String()}
	over := make(chan struct{})
	go func() { p.settle(t.Context(), time.Hour); close(over) }()
	select {
	case <-over:
		t.Fatal("the canary answers, and it went on")
	case <-time.After(3 * time.Second):
	}
	_ = canary.Close()
	select {
	case <-over:
	case <-time.After(time.Minute):
		t.Error("the canary is closed, and it waits on")
	}
}

// One closed round is no proof: a rule may come and go before it stays.
func TestTheProbeWantsSeveralClosedRoundsInARow(t *testing.T) {
	answers, asked := []bool{true, false, true, true, false, true, true, true, true}, 0
	calm(t.Context(), 0, func() bool { asked++; return answers[asked-1] })
	if asked != 8 {
		t.Errorf("it was calm after %d rounds, not 8", asked)
	}
}
