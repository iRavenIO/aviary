// Package line is the Mac line (docs/adr/0025-the-mac-line.md): the connection over which a run on a cluster asks the Mac of
// the person who made it. The gateway of the run asks, in channels with a fixed meaning, and the Mac answers. Nothing here knows
// what a channel carries.
package line

import (
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"slices"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

// Channel is what one request is about.
type Channel string

// The channels. There is no other, and none with an address in it.
const (
	Sign  Channel = "sign"  // a signature with the SSH key of the person
	Model Channel = "model" // a call to the model, with the sign-in of the Mac
	Files Channel = "files" // the project folder
)

// Limit bounds one channel.
type Limit struct {
	Open   int // requests at one time
	Minute int // requests that start in one minute
}

// Limits are the limits of both ends.
var Limits = map[Channel]Limit{Sign: {4, 30}, Model: {16, 240}, Files: {4, 600}}

// Check says why a list of channels is not one that a run can have.
func Check(allowed []Channel) error {
	if len(allowed) == 0 {
		return errors.New("line: no channel is named")
	}
	for i, c := range allowed {
		if _, known := Limits[c]; !known {
			return fmt.Errorf("line: there is no channel %.32q", string(c))
		}
		if slices.Contains(allowed[:i], c) {
			return fmt.Errorf("line: the channel %s is named twice", c)
		}
	}
	return nil
}

var (
	// ErrDown says that the line does not stand.
	ErrDown = errors.New("line: the Mac is not there")
	// ErrBroken says that the line broke while a request had no answer. Only the channel knows whether it is asked again.
	ErrBroken = errors.New("line: the line broke before the answer")
	// ErrNotAllowed says that the request of the run does not name the channel.
	ErrNotAllowed = errors.New("line: the run may not use this channel")
	// ErrTooMany says that a channel is at its limit.
	ErrTooMany = errors.New("line: too many requests on this channel")
	// ErrFailed says that the other end gave the request up. What came of the answer is not all of it.
	ErrFailed = errors.New("line: the other end gave the request up")
	// ErrOver says that the line was ended for good.
	ErrOver = errors.New("line: the line was ended")
)

// What a reset stream says.
const (
	codeNotAllowed uint32 = 1
	codeTooMany    uint32 = 2
	codeFailed     uint32 = 3
)

// gauge counts the requests of each channel.
type gauge struct {
	now func() time.Time

	mu    sync.Mutex
	open  map[Channel]int
	began map[Channel][]time.Time
}

func newGauge() *gauge {
	return &gauge{now: time.Now, open: map[Channel]int{}, began: map[Channel][]time.Time{}}
}

func (g *gauge) take(c Channel) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	g.began[c] = slices.DeleteFunc(g.began[c], func(t time.Time) bool { return now.Sub(t) >= time.Minute })
	if g.open[c] >= Limits[c].Open || len(g.began[c]) >= Limits[c].Minute {
		return false
	}
	g.open[c]++
	g.began[c] = append(g.began[c], now)
	return true
}

func (g *gauge) give(c Channel) {
	g.mu.Lock()
	g.open[c]--
	g.mu.Unlock()
}

// Request is one question and its answer. Close ends it on both ends.
type Request struct {
	s     *link.Stream
	over  <-chan struct{} // the link is gone
	close func()
	once  sync.Once
}

// Read gives the bytes of the other end. io.EOF comes only when that end said that it is done.
func (r *Request) Read(p []byte) (int, error) {
	n, err := r.s.Read(p)
	return n, r.said(err)
}

func (r *Request) Write(p []byte) (int, error) {
	n, err := r.s.Write(p)
	return n, r.said(err)
}

// CloseWrite says that no more bytes come from this end.
func (r *Request) CloseWrite() error { return r.said(r.s.CloseWrite()) }

// Close is for the end of a request that went well. It may be called more than once.
func (r *Request) Close() error {
	r.once.Do(func() {
		_ = r.s.Close()
		r.close()
	})
	return nil
}

// Fail gives the request up, so that the other end does not take what it has for the whole.
func (r *Request) Fail() {
	r.once.Do(func() {
		r.s.Reset(codeFailed)
		r.close()
	})
}

func (r *Request) said(err error) error {
	var reset *link.ResetError
	switch {
	case err == nil || errors.Is(err, io.EOF):
		return err
	case errors.As(err, &reset) && reset.Code == codeNotAllowed:
		return ErrNotAllowed
	case errors.As(err, &reset) && reset.Code == codeTooMany:
		return ErrTooMany
	case errors.As(err, &reset):
		return ErrFailed
	}
	select {
	case <-r.over:
		return ErrBroken
	default:
		return err
	}
}

func config(own tls.Certificate, peer link.Pin) link.Config {
	return link.Config{Identity: own, Peer: peer, Streams: 32}
}
