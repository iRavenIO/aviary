package keeper

import (
	"bytes"
	"context"
	"crypto/subtle"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

// Report is what the probe tells the keeper after each round. It is one JSON object on a connection of its own,
// and the keeper answers with one byte: 1 when it counts, 0 when the wall fell.
type Report struct {
	Tried   []string `json:"tried"`
	Reached []string `json:"reached"`
	// Node is the one of Tried that is on the node of the probe, which is the machine's.
	Node string `json:"node"`
}

const (
	probeProtocol = "aviary-probe/1"
	maxReport     = 64 << 10
	reportWait    = 15 * time.Second // for one report
	reportsAtOnce = 4
)

// probeTLS is TLS as the link has it (go/link/trust.go): one key exchange, and the other end is known by its key.
func probeTLS(own tls.Certificate, peer link.Pin) *tls.Config {
	return &tls.Config{
		Certificates: []tls.Certificate{own},
		MinVersion:   tls.VersionTLS13, MaxVersion: tls.VersionTLS13,
		CurvePreferences: []tls.CurveID{tls.SecP384r1MLKEM1024}, NextProtos: []string{probeProtocol},
		SessionTicketsDisabled: true, ClientAuth: tls.RequireAnyClientCert,
		InsecureSkipVerify: true, // the check by key replaces that by name and authority
		VerifyConnection: func(s tls.ConnectionState) error {
			if len(s.PeerCertificates) != 1 || s.NegotiatedProtocol != probeProtocol {
				return errors.New("keeper: not the other end of the probe's reports")
			}
			if got := link.PinOf(s.PeerCertificates[0]); subtle.ConstantTimeCompare(got[:], peer[:]) != 1 {
				return errors.New("keeper: another key than the one of the probe's reports")
			}
			return nil
		},
	}
}

// Send gives the report to the keeper. An error says that it does not count, and ErrWall that the run is over.
func (r Report) Send(ctx context.Context, keeper string, own tls.Certificate, pin link.Pin) error {
	ctx, cancel := context.WithTimeout(ctx, reportWait)
	defer cancel()
	b, err := json.Marshal(r)
	if err != nil {
		return err
	}
	c, err := (&tls.Dialer{Config: probeTLS(own, pin)}).DialContext(ctx, "tcp", keeper)
	if err != nil {
		return err
	}
	defer func() { _ = c.Close() }()
	defer context.AfterFunc(ctx, func() { _ = c.SetDeadline(time.Unix(1, 0)) })()
	if _, err := c.Write(b); err != nil {
		return err
	}
	if t, ok := c.(*tls.Conn); ok {
		if err := t.CloseWrite(); err != nil {
			return err
		}
	}
	answer := make([]byte, 1)
	if _, err := io.ReadFull(c, answer); err != nil {
		return fmt.Errorf("keeper: the report was not taken: %w", err)
	}
	if answer[0] != 1 {
		return ErrWall
	}
	return nil
}

// serveReports takes reports until the listener ends. One that breaks a rule is as if it never came.
func (w *Walls) serveReports() {
	conf := probeTLS(w.cfg.Identity, w.cfg.Probe)
	room := make(chan struct{}, reportsAtOnce)
	for {
		c, err := w.cfg.Reports.Accept()
		if err != nil {
			w.fail(Fall{Why: "the way of the probe's reports is gone"})
			return
		}
		select {
		case room <- struct{}{}:
			go func() {
				defer func() { <-room }()
				w.takeReport(tls.Server(c, conf))
			}()
		default:
			_ = c.Close()
		}
	}
}

func (w *Walls) takeReport(c *tls.Conn) {
	defer func() { _ = c.Close() }()
	ctx, cancel := context.WithTimeout(context.Background(), reportWait)
	defer cancel()
	_ = c.SetDeadline(time.Now().Add(reportWait))
	if c.HandshakeContext(ctx) != nil {
		return
	}
	b, err := io.ReadAll(io.LimitReader(c, maxReport+1))
	if err != nil || len(b) > maxReport {
		return
	}
	var r Report
	d := json.NewDecoder(bytes.NewReader(b))
	d.DisallowUnknownFields()
	if d.Decode(&r) != nil {
		return
	}
	if _, err := d.Token(); err != io.EOF {
		return
	}
	switch err := w.report(r, c.RemoteAddr().String()); {
	case err == nil:
		_, _ = c.Write([]byte{1})
	case errors.Is(err, ErrWall):
		_, _ = c.Write([]byte{0})
	}
}

// Probe tries each address once and returns those that accepted a connection.
func Probe(ctx context.Context, addresses []string, wait time.Duration) []string {
	reached := make([]bool, len(addresses))
	var all sync.WaitGroup
	for i, a := range addresses {
		all.Go(func() {
			d := net.Dialer{Timeout: wait}
			c, err := d.DialContext(ctx, "tcp", a)
			if err == nil {
				reached[i] = true
				_ = c.Close()
			}
		})
	}
	all.Wait()
	out := []string{}
	for i, a := range addresses {
		if reached[i] {
			out = append(out, a)
		}
	}
	return out
}
