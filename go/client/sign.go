package client

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/line/sign"
)

// A Signer signs for a run with the one key that the person chose for it. It believes the run and its gateway nothing: what a
// signature is for stands in the text that is signed, and the server of a connection proves itself. What cannot be checked is
// shown as told. The key stays in the SSH agent of the person.
type Signer struct {
	// Key is the public half of the chosen key, as SSH writes it.
	Key []byte
	// Agent asks the SSH agent of the person. See SSHAgent.
	Agent func(ctx context.Context, message []byte) ([]byte, error)
	// Known says whether the person knows this key of the host.
	Known func(ctx context.Context, host string, key []byte) HostKnown
	// Ask shows the question and returns the answer: AnswerDeny, AnswerOnce or AnswerSession, and nothing for no answer. It is
	// called for one question at a time.
	Ask func(context.Context, SignQuestion) string

	mu      sync.Mutex
	settled map[place]bool // for the rest of the run
	turn    chan struct{}
}

// The answers of a person.
const (
	AnswerDeny    = "deny"
	AnswerOnce    = "once"
	AnswerSession = "session"
)

// HostKnown is what this Mac knows about the key of a host.
type HostKnown int

// What a Mac can know.
const (
	HostUnknown   HostKnown = iota // the name was never seen here
	HostSame                       // the person knows this name with this key
	HostOther                      // the person knows this name with another key, or gave the key up
	HostElsewhere                  // the name was never seen here, but the key belongs to another name
)

// SignQuestion is what a signature is for. All of it was checked on this Mac, but for Host while HostChecked is not set: then the
// name is the word of the place, and HostKey is what was checked.
type SignQuestion struct {
	Key         string // the fingerprint of the person's key
	Git         bool   // a commit or a tag; else a connection
	User, Host  string
	HostKey     string // the fingerprint of the server's key
	HostChecked bool
	// HostElsewhere: the person knows the server with this key, and by another name.
	HostElsewhere bool
	OnceOnly      bool // the policies of the place allow no AnswerSession
}

// place is what an answer for the session holds for: a commit, or one user at one server.
type place struct{ user, host, key string }

const (
	// mostAnswer is how long a question to the person stays open, and mostAgent how long an agent may take. A hardware key waits
	// for a touch.
	mostAnswer = 2 * time.Minute
	mostAgent  = time.Minute
)

// Answer is the function for the channel `sign` of Client.Line.
func (s *Signer) Answer(ctx context.Context, r *line.Request) error {
	asked, err := sign.ReadAsk(r)
	if err != nil {
		return err
	}
	if err := sign.WriteAnswer(r, s.judge(ctx, asked)); err != nil {
		return err
	}
	return r.CloseWrite()
}

func no(why string) sign.Answer { return sign.Answer{Refused: why} }

func (s *Signer) judge(ctx context.Context, asked sign.Ask) sign.Answer {
	wish := sign.Parse(asked.Message)
	if wish == nil {
		return no(sign.NotKnown)
	}
	if !bytes.Equal(wish.Key, s.Key) {
		return no(sign.NotChosen)
	}
	q := SignQuestion{Key: sign.Fingerprint(s.Key), Git: wish.Git, OnceOnly: asked.OnceOnly}
	if !wish.Git {
		if !asked.Server.Proves(wish.SignIn) {
			return no(sign.NotKnown)
		}
		q.User, q.Host, q.HostKey = wish.SignIn.User, asked.Server.Name, sign.Fingerprint(asked.Server.HostKey)
		switch s.Known(ctx, q.Host, asked.Server.HostKey) {
		case HostOther:
			return no(sign.NotKnown)
		case HostSame:
			q.HostChecked = true
		case HostElsewhere:
			q.HostElsewhere = true
		}
	}
	scope, answer := s.answer(ctx, q)
	switch answer {
	case "":
		return no(sign.NoAnswer)
	case AnswerDeny:
		return sign.Answer{Refused: sign.Denied, Scope: sign.Session}
	}
	ctx, stop := context.WithTimeout(ctx, mostAgent)
	defer stop()
	reply, err := s.Agent(ctx, asked.Message)
	if err != nil || len(reply) > sign.MostMessage || !sign.Answers(asked.Message, reply) {
		return no(sign.NoKey)
	}
	return sign.Answer{Message: reply, Scope: scope}
}

// answer gives an answer for the session again, or asks the person.
func (s *Signer) answer(ctx context.Context, q SignQuestion) (scope, answer string) {
	p := place{q.User, q.Host, q.HostKey}
	settled := func() (string, bool) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.settled == nil {
			s.settled, s.turn = map[place]bool{}, make(chan struct{}, 1)
		}
		yes, is := s.settled[p]
		if yes {
			return AnswerSession, is
		}
		return AnswerDeny, is
	}
	if answer, is := settled(); is {
		return sign.Session, answer
	}
	select {
	case s.turn <- struct{}{}:
		defer func() { <-s.turn }()
	case <-ctx.Done():
		return "", ""
	}
	// The question before this one can have been about the same place.
	if answer, is := settled(); is {
		return sign.Session, answer
	}
	ctx, stop := context.WithTimeout(ctx, mostAnswer)
	defer stop()
	answer = s.Ask(ctx, q)
	if ctx.Err() != nil {
		return "", "" // the program that asked is gone, or nobody was there
	}
	switch {
	case answer == AnswerOnce, answer == AnswerSession && q.OnceOnly:
		return sign.Once, AnswerOnce
	}
	switch answer {
	case AnswerSession, AnswerDeny:
		s.mu.Lock()
		s.settled[p] = answer == AnswerSession
		s.mu.Unlock()
		return sign.Session, answer
	}
	return "", ""
}

// SSHAgent speaks with the SSH agent at a socket, one connection for each message.
func SSHAgent(socket string) func(context.Context, []byte) ([]byte, error) {
	return func(ctx context.Context, message []byte) ([]byte, error) {
		c, err := (&net.Dialer{}).DialContext(ctx, "unix", socket)
		if err != nil {
			return nil, err
		}
		defer func() { _ = c.Close() }()
		defer context.AfterFunc(ctx, func() { _ = c.Close() })()
		if _, err := c.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(message))), message...)); err != nil {
			return nil, err
		}
		var head [4]byte
		if _, err := io.ReadFull(c, head[:]); err != nil {
			return nil, err
		}
		n := binary.BigEndian.Uint32(head[:])
		if n == 0 || n > 256<<10 { // the most of OpenSSH
			return nil, errors.New("the SSH agent gave no good answer")
		}
		reply := make([]byte, n)
		_, err = io.ReadFull(c, reply)
		return reply, err
	}
}
