package line

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"net"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

// Mac is the end on the Mac. It answers.
type Mac struct {
	// Own is the key that the client made for this run, and Gateway the pin from the statement that the core signed.
	Own     tls.Certificate
	Gateway link.Pin
	// Answer has one function for each channel that the person allowed. It gets a context that ends with the link, and may
	// return at any time: the request is over then, and with an error the gateway learns that the answer is not whole. What it
	// reads is hostile input.
	Answer map[Channel]func(context.Context, *Request) error
	// Dial opens one connection to the gateway of the run for the link with this id.
	Dial func(ctx context.Context, id string) (net.Conn, error)
	// Told is called with each change of whether the line stands. It may be nil.
	Told func(up bool)
	// Pause is the first wait before a new link, and the longest is sixty times as long. One second.
	Pause time.Duration
}

// Run keeps the line until ctx ends. It returns earlier only when the line can never stand.
func (m Mac) Run(ctx context.Context) error {
	var allowed []Channel
	for c := range m.Answer {
		allowed = append(allowed, c)
	}
	if err := Check(allowed); err != nil {
		return err
	}
	if m.Pause <= 0 {
		m.Pause = time.Second
	}
	wait, gauge := m.Pause, newGauge()
	for {
		stood, err := m.link(ctx, gauge)
		if err != nil {
			return err
		}
		if stood {
			wait = m.Pause
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(wait):
		}
		wait = min(2*wait, 60*m.Pause)
	}
}

// link keeps one link to its end and says whether it ever stood.
func (m Mac) link(ctx context.Context, gauge *gauge) (stood bool, err error) {
	id := rand.Text()
	l, err := link.Guest(config(m.Own, m.Gateway), func(ctx context.Context) (net.Conn, error) { return m.Dial(ctx, id) })
	if err != nil {
		return false, err
	}
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	defer func() { _ = l.Close() }()
	go func() {
		select {
		case <-ctx.Done():
		case <-l.Done():
			stop()
		}
	}()
	go m.take(ctx, l, gauge)
	var s link.State
	up := false
	for {
		now, err := l.WaitState(ctx, s)
		s = now
		is := err == nil && now.Main && now.Frames
		if is != up {
			up, stood = is, stood || is
			if m.Told != nil {
				m.Told(up)
			}
		}
		if err != nil {
			return stood, nil //nolint:nilerr // the next link is the answer to each end of this one
		}
	}
}

// take answers what the gateway asks. A stream on the other lane, or of no channel, is refused.
func (m Mac) take(ctx context.Context, l *link.Link, gauge *gauge) {
	go func() {
		for {
			s, err := l.Accept(ctx, link.Frames)
			if err != nil {
				return
			}
			s.Reset(codeNotAllowed)
		}
	}()
	for {
		s, err := l.Accept(ctx, link.Main)
		if err != nil {
			return
		}
		c := Channel(s.Label())
		answer := m.Answer[c]
		switch {
		case answer == nil:
			s.Reset(codeNotAllowed)
			continue
		case !gauge.take(c):
			s.Reset(codeTooMany)
			continue
		}
		r := &Request{s: s, over: l.Done(), close: func() { gauge.give(c) }}
		go func() {
			if answer(ctx, r) != nil {
				r.Fail()
				return
			}
			_ = r.Close()
		}()
	}
}
