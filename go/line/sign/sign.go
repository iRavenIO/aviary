// Package sign is what goes over the channel `sign` of the Mac line: the question of a run for a signature with a key of its
// person, and the answer of the Mac. The gateway uses it to find the server of a connection, and the Mac to check a question
// by itself before it asks the person. Nothing here holds a private key.
package sign

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
)

// MostMessage is the longest message of an SSH agent that goes over the line, in either direction.
const MostMessage = 64 << 10

const (
	mostName = 253
	mostKey  = 8 << 10
	// mostFrame holds a message and a server in base64.
	mostFrame = 128 << 10
)

// Ask is one question. The Mac reads all of it as the word of somebody it does not trust.
type Ask struct {
	// Message is a request for a signature as an SSH agent gets it, without its length.
	Message []byte `json:"message"`
	// Server is the one that the gateway found to have signed the connection.
	Server *Server `json:"server,omitempty"`
	// OnceOnly says that the policies of the place allow no answer for the rest of the run.
	OnceOnly bool `json:"once_only,omitempty"`
}

// Server is a server of an open connection. Its key and its signature can be checked. Its name is what the gateway says.
type Server struct {
	Name      string `json:"name"`
	HostKey   []byte `json:"host_key"`
	Signature []byte `json:"signature"`
}

// Proves says whether this server signed the connection of the sign-in, so that the signature of the person is good there and
// nowhere else.
func (s *Server) Proves(in *SignIn) bool {
	return s != nil && in != nil && proved(s.HostKey, s.Signature, in.Session) && (in.HostKey == nil || string(in.HostKey) == string(s.HostKey))
}

// Why a question got no signature.
const (
	Denied    = "denied"     // the person said no
	NoAnswer  = "no_answer"  // nobody answered in time
	NotChosen = "not_chosen" // another key than the one that the person chose for this run
	NotKnown  = "not_known"  // no connection of this run and no commit, or a server that does not prove it
	NoKey     = "no_key"     // the Mac could not sign
)

// How long an answer holds.
const (
	Once    = "once"
	Session = "session"
)

var (
	reasons = []string{Denied, NoAnswer, NotChosen, NotKnown, NoKey}
	scopes  = []string{"", Once, Session}
)

// Answer is that of the Mac: a message of its agent, or why there is none.
type Answer struct {
	Message []byte `json:"message,omitempty"`
	Refused string `json:"refused,omitempty"`
	// Scope says for a signature, and for a denial, how long the answer of the person holds.
	Scope string `json:"scope,omitempty"`
}

func (a Ask) check() error {
	switch {
	case len(a.Message) == 0 || len(a.Message) > MostMessage:
		return errors.New("the message of the question has no good length")
	case a.Server != nil && (!host(a.Server.Name) || len(a.Server.HostKey) == 0 || len(a.Server.HostKey) > mostKey ||
		len(a.Server.Signature) == 0 || len(a.Server.Signature) > mostKey):
		return errors.New("the server of the question is not good")
	}
	return nil
}

func (a Answer) check() error {
	switch {
	case (len(a.Message) == 0) == (a.Refused == ""):
		return errors.New("the answer has a message or a reason, and not both")
	case len(a.Message) > MostMessage || a.Refused != "" && !slices.Contains(reasons, a.Refused) || !slices.Contains(scopes, a.Scope):
		return errors.New("the answer is not good")
	}
	return nil
}

// host says whether a name is one that can be shown: that of a host in small letters, or an address.
func host(name string) bool {
	return plain(name, mostName) && !strings.ContainsFunc(name, func(c rune) bool {
		return (c < 'a' || c > 'z') && (c < '0' || c > '9') && !strings.ContainsRune("-.:_[]", c)
	})
}

// WriteAsk sends a question. The sender says by the end of its side that it is whole.
func WriteAsk(w io.Writer, a Ask) error { return write(w, a, a.check()) }

// ReadAsk reads a question to its end.
func ReadAsk(r io.Reader) (Ask, error) {
	a, err := read[Ask](r)
	if err == nil {
		err = a.check()
	}
	return a, err
}

// WriteAnswer sends an answer.
func WriteAnswer(w io.Writer, a Answer) error { return write(w, a, a.check()) }

// ReadAnswer reads an answer to its end.
func ReadAnswer(r io.Reader) (Answer, error) {
	a, err := read[Answer](r)
	if err == nil {
		err = a.check()
	}
	return a, err
}

func write(w io.Writer, v any, err error) error {
	if err != nil {
		return err
	}
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

func read[T any](r io.Reader) (v T, err error) {
	b, err := io.ReadAll(io.LimitReader(r, mostFrame+1))
	if err != nil {
		return v, err
	}
	if len(b) > mostFrame {
		return v, errors.New("the message is too long")
	}
	d := json.NewDecoder(strings.NewReader(string(b)))
	d.DisallowUnknownFields()
	if err := d.Decode(&v); err != nil {
		return v, fmt.Errorf("the message is no good JSON: %w", err)
	}
	if _, err := d.Token(); !errors.Is(err, io.EOF) {
		return v, errors.New("there is more than one message")
	}
	return v, nil
}
