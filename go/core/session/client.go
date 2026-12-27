package session

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"time"

	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
)

// Client is an end that dials a core.
type Client struct {
	// Own is the key of this end: see [NewKey].
	Own tls.Certificate
	// Fingerprint is the one of the core's seal keys ([runkey.Identity.Fingerprint]). It comes from a place that
	// is trusted already, and never from the core.
	Fingerprint string
	// Now is the clock. Nil: the one of the machine.
	Now func() time.Time
}

// ErrProof is part of the error when the other end showed a proof and it is not one of the pinned core for this
// connection. Another try does not change that.
var ErrProof = errors.New("session: this is not the pinned core")

// Open makes a session over a connection, whatever carries it. The core has proved itself when Open returns.
// With an error the connection is closed. Nothing of the caller was sent before the proof.
func (c Client) Open(ctx context.Context, under net.Conn) (net.Conn, error) {
	conn, err := c.open(ctx, under)
	if err != nil {
		return nil, errors.Join(err, ignoreClosed(under.Close()))
	}
	return conn, nil
}

func ignoreClosed(err error) error {
	if errors.Is(err, net.ErrClosed) {
		return nil
	}
	return err
}

func (c Client) open(ctx context.Context, under net.Conn) (net.Conn, error) {
	stop := context.AfterFunc(ctx, func() { _ = under.SetDeadline(time.Unix(1, 0)) })
	defer stop()
	conn := tls.Client(under, config(c.Own, func(*x509.Certificate) error { return nil }))
	if err := conn.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if _, err := io.WriteString(conn, "GET "+pathProof+" HTTP/1.1\r\nHost: core\r\n\r\n"); err != nil {
		return nil, err
	}
	reader := bufio.NewReader(io.LimitReader(conn, maxProof+16<<10))
	response, err := http.ReadResponse(reader, nil)
	if err != nil {
		return nil, fmt.Errorf("session: the core did not prove itself, or does not know this key: %w", err)
	}
	text, err := io.ReadAll(io.LimitReader(response.Body, maxProof+1))
	if err = errors.Join(err, response.Body.Close()); err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusOK || reader.Buffered() != 0 {
		return nil, errors.New("session: the core did not prove itself")
	}
	if err := c.check(text, publicOf(conn.ConnectionState().PeerCertificates[0])); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrProof, err)
	}
	if !stop() {
		return nil, ctx.Err()
	}
	return conn, nil
}

// check holds a proof against the pinned fingerprint and the key that the other end has just used.
func (c Client) check(text, used []byte) error {
	value, err := record.Parse(text, maxProof)
	if err != nil || len(value.Members()) != 2 {
		return errors.New("session: the proof of the core has no known form")
	}
	identity, err := value.Get("identity").Canonical()
	if err != nil {
		return err
	}
	core, err := runkey.ReadIdentity(identity, c.Fingerprint)
	if err != nil {
		return err
	}
	signed, err := value.Get("statement").Canonical()
	if err != nil {
		return err
	}
	now := time.Now
	if c.Now != nil {
		now = c.Now
	}
	statement, err := runkey.OpenCore(signed, core, now())
	if err != nil {
		return err
	}
	if !bytes.Equal(statement.Public, used) {
		return errors.New("session: the core vouches for another key than the one that this end has")
	}
	return nil
}

// Transport gives connections of this kind to an [http.Client], for addresses that begin with https. dial opens
// what is underneath: a connection of TCP, or one that a relay passes on.
func (c Client) Transport(dial func(ctx context.Context, network, address string) (net.Conn, error), most int) *http.Transport {
	return &http.Transport{
		DialTLSContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
			defer cancel()
			under, err := dial(ctx, network, address)
			if err != nil {
				return nil, err
			}
			return c.Open(ctx, under)
		},
		TLSNextProto: map[string]func(string, *tls.Conn) http.RoundTripper{}, IdleConnTimeout: idle / 2,
		MaxConnsPerHost: most, MaxIdleConnsPerHost: most, DisableCompression: true, MaxResponseHeaderBytes: 16 << 10}
}
