package keeper

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// relayed puts a host on the list of those whose TLS nobody reads. No setting of this keeper does that yet.
type relayed struct {
	net.Conn
	host string
}

func (r relayed) Write(b []byte) (int, error) {
	c := bytes.Replace(b, []byte(`"bypass":[]`), []byte(`"bypass":["`+r.host+`"]`), 1)
	if len(c) != len(b) {
		binary.BigEndian.PutUint32(c, uint32(len(c)-4))
	}
	if _, err := r.Conn.Write(c); err != nil {
		return 0, err
	}
	return len(b), nil
}

// plug is a machine's network of one TCP connection. The way to av-netstack loses nothing and keeps the order, so
// nothing is sent twice.
type plug struct {
	t    *testing.T
	s    *link.Stream
	r    *bufio.Reader
	gw   []byte
	addr []byte
	got  chan []byte // the data of the connection; closed when the other side ends it
	rest []byte

	mu       sync.Mutex
	seq, ack uint32
}

func sum16(b []byte) uint16 {
	s := uint32(0)
	for i := 0; i < len(b); i += 2 {
		s += uint32(b[i]) << 8
		if i+1 < len(b) {
			s += uint32(b[i+1])
		}
	}
	for s > 0xffff {
		s = s&0xffff + s>>16
	}
	return ^uint16(s)
}

// send writes one packet of a protocol to addr, whose checksum stands at the position at.
func (p *plug) send(addr []byte, proto byte, at int, body []byte) {
	h := []byte{0x45, 0}
	h = binary.BigEndian.AppendUint16(h, uint16(20+len(body)))
	h = append(h, 0, 1, 0, 0, 64, proto, 0, 0)
	h = append(append(h, guestIP...), addr...)
	binary.BigEndian.PutUint16(h[10:], sum16(h))
	pseudo := append(append(append([]byte{}, guestIP...), addr...), 0, proto)
	pseudo = append(binary.BigEndian.AppendUint16(pseudo, uint16(len(body))), body...)
	binary.BigEndian.PutUint16(body[at:], sum16(pseudo))
	f := append(append(append([]byte{}, p.gw...), guestMAC...), 8, 0)
	if err := link.WritePacket(p.s, append(append(f, h...), body...)); err != nil {
		p.t.Error(err)
	}
}

const (
	fin, syn, rst, push, ack = 1, 2, 4, 8, 16
	plugPort                 = 40001
)

func (p *plug) segment(flags byte, data []byte) {
	b := binary.BigEndian.AppendUint16(nil, plugPort)
	b = binary.BigEndian.AppendUint16(b, 443)
	b = binary.BigEndian.AppendUint32(b, p.seq)
	b = binary.BigEndian.AppendUint32(b, p.ack)
	b = append(b, 5<<4, flags, 0xff, 0xff, 0, 0, 0, 0)
	p.send(p.addr, 6, 16, append(b, data...))
	p.seq += uint32(len(data))
	if flags&(syn|fin) != 0 {
		p.seq++
	}
}

// next reads IPv4 packets of one protocol, without their headers.
func (p *plug) next(proto byte) (from, body []byte, err error) {
	for {
		f, err := link.ReadPacket(p.r, make([]byte, link.MaxPacket))
		if err != nil {
			return nil, nil, err
		}
		if f[12] != 8 || f[13] != 0 || f[14+9] != proto {
			continue
		}
		ip := f[14:]
		return ip[12:16], ip[int(ip[0]&15)*4 : binary.BigEndian.Uint16(ip[2:])], nil
	}
}

// dial asks for the address of host and connects to its port 443.
func dial(t *testing.T, s *link.Stream, host string) *plug {
	t.Helper()
	p := &plug{t: t, s: s, r: bufio.NewReader(s), got: make(chan []byte, 1000), seq: 1000}
	if err := link.WritePacket(s, arpRequest()); err != nil {
		t.Fatal(err)
	}
	for p.gw == nil {
		f, err := link.ReadPacket(p.r, make([]byte, link.MaxPacket))
		if err != nil {
			t.Fatal(err)
		}
		if f[12] == 8 && f[13] == 6 && f[21] == 2 {
			p.gw = bytes.Clone(f[6:12])
		}
	}
	q := []byte{0, 7, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0}
	for _, l := range bytes.Split([]byte(host), []byte(".")) {
		q = append(append(q, byte(len(l))), l...)
	}
	q = append(q, 0, 0, 1, 0, 1)
	u := []byte{0x9c, 0x41, 0, 53}
	u = append(binary.BigEndian.AppendUint16(u, uint16(8+len(q))), 0, 0)
	p.send(gatewayIP, 17, 6, append(u, q...))
	_, b, err := p.next(17)
	if err != nil || len(b) < 8+len(q)+16 {
		t.Fatalf("no address: %x %v", b, err)
	}
	p.addr = bytes.Clone(b[len(b)-4:])
	p.segment(syn, nil)
	if _, b, err = p.next(6); err != nil || b[13]&(syn|ack) != syn|ack {
		t.Fatalf("no connection: %x %v", b, err)
	}
	p.ack = binary.BigEndian.Uint32(b[4:]) + 1
	p.segment(ack, nil)
	go p.receive()
	return p
}

func (p *plug) receive() {
	defer close(p.got)
	for {
		_, b, err := p.next(6)
		if err != nil || b[13]&(rst|fin) != 0 {
			return
		}
		data := bytes.Clone(b[b[12]>>4*4:])
		if len(data) == 0 {
			continue
		}
		p.mu.Lock()
		if fresh := binary.BigEndian.Uint32(b[4:]) == p.ack; fresh {
			p.ack += uint32(len(data))
			p.got <- data
		}
		p.segment(ack, nil)
		p.mu.Unlock()
	}
}

func (p *plug) Read(b []byte) (int, error) {
	if len(p.rest) == 0 {
		var ok bool
		if p.rest, ok = <-p.got; !ok {
			return 0, io.EOF
		}
	}
	n := copy(b, p.rest)
	p.rest = p.rest[n:]
	return n, nil
}

func (p *plug) Write(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for at := 0; at < len(b); at += 1200 {
		p.segment(ack|push, b[at:min(at+1200, len(b))])
	}
	return len(b), nil
}

func (p *plug) Close() error                     { return nil }
func (p *plug) LocalAddr() net.Addr              { return nil }
func (p *plug) RemoteAddr() net.Addr             { return nil }
func (p *plug) SetDeadline(time.Time) error      { return nil }
func (p *plug) SetReadDeadline(time.Time) error  { return nil }
func (p *plug) SetWriteDeadline(time.Time) error { return nil }

// A connection that nobody reads is open through the real helpers when the log is in danger. It is closed then, and
// not only held up: after the cut it does not go on. The model server is the stand-in inside the injector.
func TestAnOpenConnectionIsClosedWithTheLog(t *testing.T) {
	t.Parallel()
	const host = "api.openai.com"
	b, _, tunnel := realBench(t, "av-injector-standin", host)
	b.until(run.Running)
	p := dial(t, <-tunnel, host)
	c := tls.Client(p, &tls.Config{ServerName: host, InsecureSkipVerify: true}) // whose certificate it is does not matter
	ask := func() error {
		if _, err := io.WriteString(c, "GET / HTTP/1.1\r\nHost: "+host+"\r\n\r\n"); err != nil {
			return err
		}
		_, err := c.Read(make([]byte, 4096))
		return err
	}
	if err := ask(); err != nil {
		t.Fatalf("the connection does not work: %v", err)
	}
	ended := func() (all []logged) {
		for _, l := range b.core.records() {
			if l.Attrs["host"] == host && l.Kind == "net" {
				all = append(all, l)
			}
		}
		return all
	}
	if got := ended(); len(got) != 0 {
		t.Fatalf("the connection was not relayed: %+v", got)
	}
	b.core.set(func() { b.core.cut = intake.CutFull })
	_ = b.k.store.Record(context.Background(), run.Record{Kind: "system"})
	eventually(t, "the end of the connection", func() bool { return len(ended()) > 0 })
	if r, _ := b.k.Driver().Run(); r.State != run.StateCutOff {
		t.Errorf("the run is %s", r.State)
	}
	b.core.set(func() { b.core.cut = "" })
	_ = b.k.store.Record(context.Background(), run.Record{Kind: "system"})
	eventually(t, "the way out", b.k.gateway.frames.pass.Load)
	again := make(chan error, 1)
	go func() { again <- ask() }()
	select {
	case err := <-again:
		if err == nil {
			t.Error("the old connection goes on")
		}
	case <-time.After(3 * time.Second): // or nobody answers it
	}
	b.cancel()
	b.over()
}

// A part that is lost blocks the helpers at once, while the program still takes its time to end.
func TestALostPartBlocksTheHelpers(t *testing.T) {
	t.Parallel()
	h := newHelpers(t)
	g, _ := started(t, h)
	_ = h.conns.Injector.Control.Close() // one that is gone does not keep the others open
	g.fail(io.ErrUnexpectedEOF)
	for _, name := range []string{"proxy", "netstack"} {
		eventually(t, "the block of the "+name, func() bool { return h.ends[name].kinds() == "start set-mode:"+pod.ModeBlocked })
	}
}
