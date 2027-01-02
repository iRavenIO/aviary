package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha512"
	"crypto/x509"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/passfd"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/link"
)

func pair(t *testing.T) (a, b *net.UnixConn) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	var out [2]*net.UnixConn
	for i, fd := range fds {
		f := os.NewFile(uintptr(fd), "pair")
		c, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		out[i] = c.(*net.UnixConn)
		t.Cleanup(func() { _ = c.Close() })
	}
	return out[0], out[1]
}

// keeper is what the keeper of a run has.
type keeper struct {
	control *net.UnixConn
	records *wire.Reader
	streams *passfd.Channel
	over    chan error
}

func started(t *testing.T) keeper {
	t.Helper()
	c1, c2 := pair(t)
	r1, r2 := pair(t)
	s1, s2 := pair(t)
	k := keeper{control: c1, records: wire.NewReader(r1), streams: passfd.New(s1), over: make(chan error, 1)}
	go func() { k.over <- serve(c2, r2, s2) }()
	return k
}

func (k keeper) send(t *testing.T, m wire.Message) {
	t.Helper()
	if err := wire.WriteMessage(wire.NewWriter(k.control), m); err != nil {
		t.Fatal(err)
	}
}

func (k keeper) read(t *testing.T) wire.Message {
	t.Helper()
	m, err := wire.ReadMessage(k.records, wire.RecordChannel)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func (k keeper) ended(t *testing.T) error {
	t.Helper()
	select {
	case err := <-k.over:
		return err
	case <-time.After(20 * time.Second):
		t.Fatal("it did not end")
		return nil
	}
}

func TestTheLineStandsAndEndsWithTheRun(t *testing.T) {
	k := started(t)
	own, pin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	k.send(t, wire.LineConfig{Pin: base64.StdEncoding.EncodeToString(pin[:]), Channels: []string{"sign"}})
	raw, err := base64.StdEncoding.DecodeString(k.read(t).(wire.LineKey).Public)
	if err != nil {
		t.Fatal(err)
	}
	public, err := ecdsa.ParseUncompressedPublicKey(elliptic.P384(), append([]byte{4}, raw...))
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(public)
	if err != nil {
		t.Fatal(err)
	}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	mac := line.Mac{
		Own: own, Gateway: sha512.Sum384(der), Pause: 10 * time.Millisecond,
		Answer: map[line.Channel]func(context.Context, *line.Request) error{line.Sign: func(_ context.Context, r *line.Request) error {
			if b, err := io.ReadAll(r); err != nil || string(b) != "a question" {
				return fmt.Errorf("%q, %w", b, err)
			}
			_, _ = io.WriteString(r, "an answer")
			return r.CloseWrite()
		}},
		Dial: func(_ context.Context, id string) (net.Conn, error) {
			c, err := k.streams.Open()
			if err == nil {
				_, err = c.Write([]byte(id + "\n"))
			}
			return c, err
		},
	}
	away := make(chan struct{})
	go func() { _ = mac.Run(ctx); close(away) }()
	if s := k.read(t).(wire.LineState); !s.Up {
		t.Fatal("the line does not stand")
	}
	// What the keeper asks on an allowed channel goes to the Mac and comes back. Nothing else has an answer.
	for head, want := range map[string]string{
		wire.LineHead("sign"): "an answer", wire.LineHead("model"): "", wire.LineHead("signs"): "", strings.Repeat("1", 26) + "\n": "",
	} {
		c, err := k.streams.Open()
		if err != nil {
			t.Fatal(err)
		}
		_ = c.SetDeadline(time.Now().Add(20 * time.Second))
		_, _ = io.WriteString(c, head+"a question")
		_ = c.(*net.UnixConn).CloseWrite()
		if got, _ := io.ReadAll(c); string(got) != want {
			t.Errorf("%q: the answer is %q", head, got)
		}
		_ = c.Close()
	}
	stop()
	<-away
	if s := k.read(t).(wire.LineState); s.Up {
		t.Fatal("the line still stands")
	}
	_ = k.control.Close()
	if err := k.ended(t); err != nil {
		t.Fatal(err)
	}
}

func TestWhatIsNoMessageOfTheKeeperEndsIt(t *testing.T) {
	good := wire.LineConfig{Pin: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 48)), Channels: []string{"files"}}
	k := started(t)
	k.send(t, wire.MakeSealingKey{})
	if k.ended(t) == nil {
		t.Error("another first message was taken")
	}
	k = started(t)
	k.send(t, good)
	k.read(t)
	k.send(t, good)
	if k.ended(t) == nil {
		t.Error("a second order was taken")
	}
}

func TestTheFirstLineOfAConnection(t *testing.T) {
	id := strings.Repeat("A", 26)
	for given, good := range map[string]bool{id + "\n": true, wire.LineHead("sign"): true, id + "\r": false} {
		a, b := pair(t)
		if _, err := a.Write([]byte(given + "rest")); err != nil {
			t.Fatal(err)
		}
		got, err := headOf(b)
		if (err == nil) != good || good && got+"\n" != given {
			t.Errorf("%q: %q, %v", given, got, err)
		}
		rest := make([]byte, 4)
		if _, err := b.Read(rest); err != nil || string(rest) != "rest" {
			t.Errorf("%q: a byte of the Mac is gone: %q, %v", given, rest, err)
		}
	}
}

func TestItRunsInAPodOnly(t *testing.T) {
	if code := run(nil, new(strings.Builder), new(strings.Builder), nil); code != 2 {
		t.Errorf("code %d", code)
	}
	var out strings.Builder
	if code := run([]string{"--version"}, &out, new(strings.Builder), nil); code != 0 || !strings.HasPrefix(out.String(), "av-line ") {
		t.Errorf("code %d, %q", code, out.String())
	}
}
