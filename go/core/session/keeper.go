package session

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"
)

// A client speaks to the core alone. For the calls that need the living machine the core dials the keeper of the run
// and hands the call on. The keeper knows no person and no key of one: it takes a call only on a connection that the
// core made and has proved, and there it believes who the caller is.

// The headers with which the core hands a call on.
const (
	// ActorHeader is the caller, whom the core has checked: JSON of the schema Actor of the run API.
	ActorHeader = "aviary-actor"
	// RequestHeader is the id under which the core answers the call.
	RequestHeader = "aviary-request-id"
)

const (
	proofTime = 15 * time.Second
	proofsNow = 16 // connections at one time that have not proved themselves yet
)

// Open makes a session from the core to a keeper, over a connection that somebody made to it. keeper is the pin of
// the keeper's key, as the operator wrote it down. The core proves itself first, so the keeper reads nothing of a
// stranger. With an error the connection is closed.
func (p *Prover) Open(ctx context.Context, under net.Conn, keeper string) (net.Conn, error) {
	conn, err := p.open(ctx, under, keeper)
	if err != nil {
		return nil, errors.Join(err, ignoreClosed(under.Close()))
	}
	return conn, nil
}

func (p *Prover) open(ctx context.Context, under net.Conn, keeper string) (net.Conn, error) {
	stop := context.AfterFunc(ctx, func() { _ = under.SetDeadline(time.Unix(1, 0)) })
	defer stop()
	conn := tls.Client(under, config(p.own, func(cert *x509.Certificate) error {
		if PinOf(cert) != keeper {
			return ErrStranger
		}
		return nil
	}))
	if err := conn.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	text, err := p.statement()
	if err != nil {
		return nil, err
	}
	if _, err := conn.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(text))), text...)); err != nil {
		return nil, err
	}
	if !stop() {
		return nil, ctx.Err()
	}
	return conn, nil
}

// FromCore gives a listener whose connections all come from the pinned core. own is the key of the keeper. Nobody
// else is answered, and a stranger who says nothing keeps nobody waiting.
func FromCore(ln net.Listener, own tls.Certificate, fingerprint string) net.Listener {
	l := &fromCore{Listener: ln, proven: make(chan net.Conn), closed: make(chan struct{}), core: Client{Own: own, Fingerprint: fingerprint}}
	go l.take()
	return l
}

type fromCore struct {
	net.Listener
	core   Client
	proven chan net.Conn
	once   sync.Once
	closed chan struct{}
	why    error // set before closed is
}

func (l *fromCore) end(why error) {
	l.once.Do(func() {
		l.why = why
		close(l.closed)
	})
}

func (l *fromCore) take() {
	places := make(chan struct{}, proofsNow)
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			l.end(err)
			return
		}
		select {
		case places <- struct{}{}:
		default:
			_ = c.Close()
			continue
		}
		go func() {
			conn, err := l.prove(c)
			<-places
			if err != nil {
				_ = c.Close()
				return
			}
			select {
			case l.proven <- conn:
			case <-l.closed:
				_ = c.Close()
			}
		}()
	}
}

func (l *fromCore) prove(under net.Conn) (net.Conn, error) {
	if err := under.SetDeadline(time.Now().Add(proofTime)); err != nil {
		return nil, err
	}
	conn := tls.Server(under, config(l.core.Own, func(*x509.Certificate) error { return nil }))
	if err := conn.Handshake(); err != nil {
		return nil, err
	}
	var size [4]byte
	if _, err := io.ReadFull(conn, size[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(size[:])
	if n == 0 || n > maxProof {
		return nil, ErrProof
	}
	text := make([]byte, n)
	if _, err := io.ReadFull(conn, text); err != nil {
		return nil, err
	}
	if err := l.core.check(text, publicOf(conn.ConnectionState().PeerCertificates[0])); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrProof, err)
	}
	return conn, under.SetDeadline(time.Time{})
}

// Accept is part of [net.Listener].
func (l *fromCore) Accept() (net.Conn, error) {
	select {
	case c := <-l.proven:
		return c, nil
	case <-l.closed:
		return nil, l.why
	}
}

// Close is part of [net.Listener].
func (l *fromCore) Close() error {
	l.end(net.ErrClosed)
	return l.Listener.Close()
}
