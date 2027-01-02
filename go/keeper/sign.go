package keeper

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/line/sign"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// A program of the run asks for a signature with the SSH key of the person. The keeper finds the connection that it is for, puts
// the question on the line, and writes down what came of it. It decides nothing: the Mac checks the question again, and only
// there the person answers.

const (
	// mostSigning are the questions of a run at one time. The guest keeps the same limit.
	mostSigning = 4
	// askedWait is how long the guest may take to send its question.
	askedWait = 30 * time.Second
	// serverWait is how long the record of a connection may come after the question about it.
	serverWait = 2 * time.Second
	// lineAgain is the wait before a question goes on the line again that broke under it.
	lineAgain = time.Second
	// mostBroken is how often a question may end without an answer while the line stands.
	mostBroken = 3
	// mostAnswered is what the Mac can need: a person has two minutes, and a key with a button one.
	mostAnswered = 4 * time.Minute
	// mostServers are the open connections over SSH that are remembered.
	mostServers = 64
)

// signing is what the keeper knows for questions about a signature.
type signing struct {
	places chan struct{}
	pause  time.Duration

	mu      sync.Mutex
	names   map[uint64]string // the open connections over SSH
	servers map[uint64]sign.Server
	open    []run.AccessRequest
}

func newSigning() *signing {
	return &signing{places: make(chan struct{}, mostSigning), pause: lineAgain, names: map[uint64]string{}, servers: map[uint64]sign.Server{}}
}

// saw looks at a record of the proxy for the servers of the open connections.
func (s *signing) saw(m pod.Message) {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch v := m.(type) {
	case pod.SSHStream:
		if !v.Open {
			delete(s.names, v.ID)
			delete(s.servers, v.ID)
		} else if len(s.names) < mostServers {
			s.names[v.ID] = v.Name
		}
	case pod.SSHSession:
		if s.names[v.ID] == v.Name && v.Name != "" {
			s.servers[v.ID] = sign.Server{Name: v.Name, HostKey: v.HostKey, Signature: v.Signature}
		}
	}
}

// server finds the one open connection that the sign-in is for.
func (s *signing) server(in *sign.SignIn) *sign.Server {
	s.mu.Lock()
	defer s.mu.Unlock()
	var found *sign.Server
	for _, one := range s.servers {
		if one.Proves(in) {
			if found != nil {
				return nil
			}
			found = &one
		}
	}
	return found
}

// asked are the questions that wait for the person.
func (s *signing) asked() []run.AccessRequest {
	s.mu.Lock()
	defer s.mu.Unlock()
	all := slices.Clone(s.open)
	for i := range all { // its time begins when the line stands
		all[i].ExpiresAt = run.Time{Time: time.Now().Add(mostAnswered).UTC().Truncate(time.Millisecond)}
	}
	return all
}

// has says whether a question for a signature has this id.
func (s *signing) has(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.ContainsFunc(s.open, func(q run.AccessRequest) bool { return q.ID == id })
}

// signs says whether the programs of the run may ask for a signature.
func (l *macLine) signs() bool {
	return l.asked != nil && slices.Contains(l.asked.Channels, string(line.Sign))
}

// sign answers one question of the guest. What it reads is hostile.
func (k *Keeper) sign(ctx context.Context, s *link.Stream) {
	defer func() { _ = s.Close() }()
	late := time.AfterFunc(askedWait, func() { _ = s.Close() })
	message, err := link.ReadSigned(s)
	late.Stop()
	if err != nil {
		return
	}
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	go func() {
		// The guest sends nothing more. The end of its side says that the program is gone.
		_, _ = s.Read(make([]byte, 1))
		stop()
	}()
	g := k.gateway.line.signing
	select {
	case g.places <- struct{}{}:
		defer func() { <-g.places }()
	default:
		_ = link.WriteSigned(s, sign.Failure())
		return
	}
	reply := k.signed(ctx, message)
	if reply == nil {
		reply = sign.Failure()
	}
	if ctx.Err() == nil {
		_ = link.WriteSigned(s, reply)
	}
}

// signed gives the reply to a message, or nil.
func (k *Keeper) signed(ctx context.Context, message []byte) []byte {
	var key []byte
	if _, text, there := strings.Cut(k.gateway.line.asked.SSHKey, " "); there {
		key, _ = base64.StdEncoding.DecodeString(text)
	}
	if sign.IsList(message) {
		return sign.Listed(key, "aviary")
	}
	wish := sign.Parse(message)
	if wish == nil || !bytes.Equal(wish.Key, key) {
		return nil // no use that is known, or a key that the program was not shown
	}
	rules := k.rules.asks.rules
	ask := sign.Ask{Message: message, OnceOnly: !slices.Contains(rules.answers, answerSession)}
	target := "a commit or a tag"
	attrs := map[string]any{"fingerprint": sign.Fingerprint(wish.Key)}
	if wish.SignIn != nil {
		for end := time.Now().Add(serverWait); ask.Server == nil; {
			if ask.Server = k.gateway.line.signing.server(wish.SignIn); ask.Server != nil {
				break
			}
			if time.Now().After(end) || !pause(ctx, serverWait/20) {
				return nil // a text for no connection of this run
			}
		}
		target = wish.SignIn.User + "@" + ask.Server.Name
		attrs["hostKey"] = sign.Fingerprint(ask.Server.HostKey)
	}
	now := time.Now().UTC().Truncate(time.Millisecond)
	q := run.AccessRequest{ID: "req_" + short12() + short12(), Kind: "ssh", Target: target, RaisedAt: run.Time{Time: now}, Answers: []string{}}
	program := &run.Actor{Kind: "program", VouchedBy: "cluster"}
	if !rules.ssh || len(rules.answers) == 0 {
		k.rules.note(q, "raised", "", program, attrs)
		attrs["policy"] = "access"
		k.rules.note(q, "answered", answerDeny, nil, attrs)
		return nil
	}
	g := k.gateway.line.signing
	g.mu.Lock()
	g.open = append(g.open, q)
	g.mu.Unlock()
	defer func() {
		g.mu.Lock()
		g.open = slices.DeleteFunc(g.open, func(o run.AccessRequest) bool { return o.ID == q.ID })
		g.mu.Unlock()
	}()
	k.rules.note(q, "raised", "", program, attrs)
	a, err := k.gateway.onLine(ctx, ask)
	good := err == nil && a.Message != nil && sign.Answers(message, a.Message)
	by := &k.cfg.Run.CreatedBy // nobody else holds the key of the line
	switch {
	case good:
		if a.Scope != answerSession {
			a.Scope = answerOnce
		}
		k.rules.note(q, "answered", a.Scope, by, attrs)
		return a.Message
	case ctx.Err() != nil:
		k.rules.note(q, "dropped", "", nil, attrs)
	case err != nil || a.Refused == sign.NoAnswer:
		k.rules.note(q, "expired", "", nil, attrs)
	case a.Refused == sign.Denied:
		k.rules.note(q, "answered", answerDeny, by, attrs)
	default:
		attrs["refused"] = a.Refused
		if a.Refused == "" {
			attrs["refused"] = sign.NoKey
		}
		k.rules.note(q, "answered", answerDeny, nil, attrs)
	}
	return nil
}

// onLine puts a question to the Mac. Without the line it waits, as long as somebody waits for the answer.
func (g *gateway) onLine(ctx context.Context, ask sign.Ask) (sign.Answer, error) {
	for broken := 0; ; {
		for !g.line.up.Load() {
			if !pause(ctx, g.line.signing.pause) {
				return sign.Answer{}, ctx.Err()
			}
		}
		a, err := g.putOnLine(ctx, ask)
		if err == nil {
			return a, nil
		}
		// A line that broke under the question is no answer, and the time it takes until both ends know is none either.
		if !pause(ctx, g.line.signing.pause) {
			return sign.Answer{}, ctx.Err()
		}
		if g.line.up.Load() {
			if broken++; broken == mostBroken {
				return sign.Answer{}, err
			}
		}
	}
}

func (g *gateway) putOnLine(ctx context.Context, ask sign.Ask) (sign.Answer, error) {
	c, err := g.openLine()
	if err != nil {
		return sign.Answer{}, err
	}
	defer func() { _ = c.Close() }()
	defer context.AfterFunc(ctx, func() { _ = c.Close() })()
	_ = c.SetDeadline(time.Now().Add(mostAnswered))
	if _, err := io.WriteString(c, pod.LineHead(string(line.Sign))); err != nil {
		return sign.Answer{}, err
	}
	if err := sign.WriteAsk(c, ask); err != nil {
		return sign.Answer{}, err
	}
	half, is := c.(interface{ CloseWrite() error })
	if !is {
		return sign.Answer{}, errors.New("keeper: a connection to av-line has no two ends")
	}
	if err := half.CloseWrite(); err != nil {
		return sign.Answer{}, err
	}
	a, err := sign.ReadAnswer(c)
	if err != nil {
		return a, fmt.Errorf("keeper: %w", err)
	}
	return a, nil
}

// pause waits, and says false when ctx ended before.
func pause(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return true
	case <-ctx.Done():
		return false
	}
}
