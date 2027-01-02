package client

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/record"
)

// The Mac line (docs/adr/0025): a run asks this Mac, over a connection that the Mac opens. The place carries it and cannot read it.

const lineName = "aviary.line.v1alpha1"

// LineAnswers has one function for each channel that the person allowed. What a function reads comes from a run and is hostile.
type LineAnswers = map[line.Channel]func(context.Context, *line.Request) error

// NewLine makes the key of this Mac for one run, and what the request of that run says about it. Without the key nobody takes
// the line up again, so whoever wants that after a new start keeps it where only the person can read it.
func NewLine(channels ...line.Channel) (tls.Certificate, *Line, error) {
	if err := line.Check(channels); err != nil {
		return tls.Certificate{}, nil, err
	}
	own, pin, err := link.NewIdentity()
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	asked := &Line{Pin: "sha384:" + hex.EncodeToString(pin[:])}
	for _, c := range channels {
		asked.Channels = append(asked.Channels, string(c))
	}
	return own, asked, nil
}

// Line answers a run that Create gave until ctx ends, and comes back after a break. asked is the line of its request, and answers
// has the same channels. Before the first connection it checks that the core of the place signed the key of the other end, as for
// a secret. told is called with each change of whether the line stands.
func (c *Client) Line(ctx context.Context, run Run, own tls.Certificate, asked Line, answers LineAnswers, told func(up bool)) error {
	if len(answers) != len(asked.Channels) || slices.ContainsFunc(asked.Channels, func(name string) bool { return answers[line.Channel(name)] == nil }) {
		return errors.New("there are not the answers for the channels of the line")
	}
	body, err := c.runKeys(ctx, run)
	if err != nil {
		return err
	}
	gateway, err := linePin(body)
	if err != nil {
		return err
	}
	return line.Mac{Own: own, Gateway: gateway, Answer: answers, Told: told, Dial: func(ctx context.Context, id string) (net.Conn, error) {
		return c.dialLine(ctx, run.ID, id)
	}}.Run(ctx)
}

// KeptLine is what a program needs to take the line of a run up again after a new start. It has the private key of the line: keep
// it where only the person can read it, and as long as the run.
type KeptLine struct {
	Run string `json:"run"`
	// Asked is the sum of the request that made the run.
	Asked string `json:"asked"`
	Line  Line   `json:"line"`
	Own   []byte `json:"own"` // the certificate
	Key   []byte `json:"key"` // and its key, in PKCS 8
	// SignWith is the public half of the SSH key that the person chose for the run.
	SignWith []byte `json:"sign_with,omitempty"`
	// Model is the sign-in of this machine that pays for the calls of the run to its model.
	Model *KeptModel `json:"model,omitempty"`
	// Folder is the folder of this machine that the run has a live copy of.
	Folder *KeptFolder `json:"folder,omitempty"`
}

// KeptModel names a sign-in and has nothing of it. See ReadSignInWay.
type KeptModel struct {
	Agent  string `json:"agent"`
	Slot   string `json:"slot"`
	Choice string `json:"choice"`
}

// KeepLine gives what is to be kept for a run that Create gave, or for none yet.
func KeepLine(run Run, own tls.Certificate, asked Line) (KeptLine, error) {
	key, err := x509.MarshalPKCS8PrivateKey(own.PrivateKey)
	if err != nil {
		return KeptLine{}, err
	}
	return KeptLine{Run: run.ID, Asked: run.asked, Line: asked, Own: own.Certificate[0], Key: key}, nil
}

// TakeUp is Line for what KeepLine gave.
func (c *Client) TakeUp(ctx context.Context, kept KeptLine, answers LineAnswers, told func(up bool)) error {
	key, err := x509.ParsePKCS8PrivateKey(kept.Key)
	if err != nil {
		return errors.New("the key of the line is not good")
	}
	own, err := x509.ParseCertificate(kept.Own)
	if err != nil {
		return errors.New("the certificate of the line is not good")
	}
	return c.Line(ctx, Run{ID: kept.Run, asked: kept.Asked}, tls.Certificate{Certificate: [][]byte{kept.Own}, PrivateKey: key, Leaf: own}, kept.Line, answers, told)
}

// linePin gives the pin of the key of av-line out of a statement whose signatures were checked.
func linePin(body record.Value) (pin link.Pin, err error) {
	found := false
	for _, key := range body.Get("keys").Items() {
		if use, _ := key.Get("use").Text(); use != "line" {
			continue
		}
		alg, _ := key.Get("alg").Text()
		raw, ok := bytesOf(key.Get("public"))
		if alg != "ecdsa-p384" || !ok || len(raw) != 96 || found {
			return link.Pin{}, errKey
		}
		public, err := ecdsa.ParseUncompressedPublicKey(elliptic.P384(), append([]byte{4}, raw...))
		if err != nil {
			return link.Pin{}, errKey
		}
		der, err := x509.MarshalPKIXPublicKey(public)
		if err != nil {
			return link.Pin{}, errKey
		}
		pin, found = sha512.Sum384(der), true
	}
	if !found {
		return link.Pin{}, errors.New("the run has no line to a Mac")
	}
	return pin, nil
}

// dialLine opens one connection to the end of the line in the run.
func (c *Client) dialLine(ctx context.Context, run, id string) (net.Conn, error) {
	// The call lives as long as the connection, and ctx may be that of the beginning only.
	lasting, end := context.WithCancel(context.WithoutCancel(ctx))
	early := context.AfterFunc(ctx, end)
	w, err := c.openAs(lasting, lineName, "/runs/"+run+"/line", url.Values{"link": {id}})
	if !early() && err == nil {
		_ = w.Close()
		err = ctx.Err()
	}
	if err != nil {
		end()
		return nil, err
	}
	return newLineConn(w, end), nil
}

// lineConn is a connection whose bytes are the content of binary messages.
type lineConn struct {
	raw    io.ReadWriteCloser
	socket *socket
	end    func()
	once   sync.Once

	in    chan []byte
	over  chan struct{}
	rest  []byte
	mu    sync.Mutex
	until time.Time
	moved chan struct{} // closed when until changed
}

func newLineConn(raw io.ReadWriteCloser, end func()) *lineConn {
	c := &lineConn{raw: raw, end: end, in: make(chan []byte), over: make(chan struct{}), moved: make(chan struct{})}
	c.socket = &socket{r: bufio.NewReader(raw), w: raw, giveUp: func() { _ = c.Close() }, limit: time.Minute}
	go func() {
		defer close(c.in)
		for {
			b, err := c.socket.read()
			if err != nil {
				return
			}
			select {
			case c.in <- b:
			case <-c.over:
				return
			}
		}
	}()
	return c
}

func (c *lineConn) Read(b []byte) (int, error) {
	for len(c.rest) == 0 {
		c.mu.Lock()
		until, moved := c.until, c.moved
		c.mu.Unlock()
		var late <-chan time.Time
		if !until.IsZero() {
			left := time.Until(until)
			if left <= 0 {
				return 0, timeoutError{}
			}
			t := time.NewTimer(left)
			defer t.Stop()
			late = t.C
		}
		select {
		case <-c.over:
			return 0, net.ErrClosed
		case <-late:
		case <-moved:
		case next, more := <-c.in:
			if !more {
				return 0, io.ErrUnexpectedEOF
			}
			c.rest = next
		}
	}
	n := copy(b, c.rest)
	c.rest = c.rest[n:]
	return n, nil
}

// Write sends b in messages of at most 32 KiB. One that the other end does not take for a minute ends the connection, so there is
// no other deadline.
func (c *lineConn) Write(b []byte) (int, error) {
	done := 0
	for part := range slices.Chunk(b, 32<<10) {
		select {
		case <-c.over:
			return done, net.ErrClosed
		default:
		}
		if err := c.socket.write(0x2, part); err != nil {
			return done, err
		}
		done += len(part)
	}
	return done, nil
}

func (c *lineConn) Close() error {
	c.once.Do(func() {
		close(c.over)
		_ = c.raw.Close()
		c.end()
	})
	return nil
}

func (c *lineConn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.until = t
	close(c.moved)
	c.moved = make(chan struct{})
	return nil
}

func (c *lineConn) SetDeadline(t time.Time) error    { return c.SetReadDeadline(t) }
func (c *lineConn) SetWriteDeadline(time.Time) error { return nil }
func (c *lineConn) LocalAddr() net.Addr              { return lineAddr{} }
func (c *lineConn) RemoteAddr() net.Addr             { return lineAddr{} }

type lineAddr struct{}

func (lineAddr) Network() string { return "aviary" }
func (lineAddr) String() string  { return "line" }

// timeoutError is what net asks of the end of a deadline.
type timeoutError struct{}

func (timeoutError) Error() string   { return "the time for this connection is over" }
func (timeoutError) Timeout() bool   { return true }
func (timeoutError) Temporary() bool { return true }

// runKeys gives the statement about the keys of a run, after the checks that open makes.
func (c *Client) runKeys(ctx context.Context, run Run) (record.Value, error) {
	if !record.IsRunID(run.ID) {
		return record.Value{}, errRun
	}
	var key signedKey
	err := c.supply(ctx, func() error {
		r, err := c.request(ctx, http.MethodGet, "/runs/"+run.ID+"/sealing-key", nil, nil, "")
		if err != nil {
			return err
		}
		key = signedKey{}
		_, err = c.json(r, http.StatusOK, &key)
		return err
	})
	if err != nil {
		return record.Value{}, err
	}
	if c.caller == "" && c.cluster != nil {
		// A later call with a new client: the cluster says who this is.
		if c.caller, err = c.cluster.front.Who(ctx); err != nil {
			return record.Value{}, err
		}
	}
	return key.check(c.core, run.ID, run.asked, c.caller, time.Now())
}
