package keeper

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const testMAC = "02:00:00:00:00:01"

// guest is a stand-in for the guest program. A field that is set changes what it does.
type guest struct {
	t    *testing.T
	link *link.Link

	hello      link.Hello
	configured link.Configured
	probe      bool // it really tries the probes, as a pod without a rule would find
	onConfig   func(g *guest, c link.Configure)
	onStart    func(g *guest, s link.Start)
	files      func(g *guest, m link.Message, s *link.Stream)
	resized    chan link.Size // what size the program got

	mu      sync.Mutex
	control *link.Stream
	config  link.Configure
	start   *link.Start
	stops   int
	halts   []bool
	signals int
	over    bool
}

func (g *guest) send(m link.Message) {
	g.mu.Lock()
	defer g.mu.Unlock()
	_ = link.WriteMessage(g.control, m) // the keeper can have ended the link
}

func (g *guest) serve(ctx context.Context) {
	c, err := g.link.Accept(ctx, link.Main)
	if err != nil {
		return
	}
	g.control = c
	g.send(g.hello)
	if g.files != nil {
		go func() {
			for {
				s, err := g.link.Accept(ctx, link.Main)
				if err != nil {
					return
				}
				if m, err := link.ReadMessage(s, link.FilesChannel, link.KeeperSide); err == nil {
					g.files(g, m, s)
				}
			}
		}()
	}
	for {
		m, err := link.ReadMessage(c, link.ControlChannel, link.KeeperSide)
		if err != nil {
			return
		}
		switch v := m.(type) {
		case link.Configure:
			g.mu.Lock()
			g.config = v
			g.mu.Unlock()
			if g.probe {
				g.configured.Reached = Probe(ctx, v.Probes, time.Second)
			}
			if g.onConfig != nil {
				g.onConfig(g, v)
			}
			g.send(g.configured)
		case link.Start:
			g.mu.Lock()
			if v.ID == link.MainExec {
				g.start = &v
			}
			g.mu.Unlock()
			g.onStart(g, v)
		case link.Resize:
			g.resized <- v.Size
		case link.Halt:
			g.mu.Lock()
			g.halts = append(g.halts, v.On)
			g.mu.Unlock()
		case link.Signal:
			g.mu.Lock()
			g.signals++
			g.mu.Unlock()
			g.send(link.Exited{ID: v.ID, Signal: 9})
		case link.Stop:
			g.mu.Lock()
			g.stops++
			over := g.over || g.start == nil
			g.over = true
			g.mu.Unlock()
			if !over {
				g.send(link.Exited{ID: link.MainExec, Signal: 15})
			}
			g.send(link.Stopped{})
		}
	}
}

func (g *guest) open(ch link.Channel, id string) *link.Stream {
	s, err := g.link.OpenChannel(context.Background(), ch, id)
	if err != nil {
		return nil
	}
	return s
}

// run is a program that writes and ends with status.
func (g *guest) run(stdout, stderr string, status int) {
	o, e := g.open(link.OutputChannel, link.MainExec), g.open(link.ErrorChannel, link.MainExec)
	g.send(link.Started{ID: link.MainExec})
	_, _ = io.WriteString(o, stdout)
	_, _ = io.WriteString(e, stderr)
	_, _ = o.CloseWrite(), e.CloseWrite()
	g.mu.Lock()
	g.over = true
	g.mu.Unlock()
	g.send(link.Exited{ID: link.MainExec, Status: status})
}

// stays is a program that runs until it is stopped.
func stays(g *guest, _ link.Start) {
	g.open(link.OutputChannel, link.MainExec)
	g.open(link.ErrorChannel, link.MainExec)
	g.send(link.Started{ID: link.MainExec})
}

// helpers stand in for the three helpers. They have the real messages and no rules.
type helpers struct {
	conns pod.Conns
	ends  map[string]*end
}

type end struct {
	control, records, frames net.Conn
	mu                       sync.Mutex
	got                      []control
	silent                   bool                                  // it does not end after a stop
	keeps                    bool                                  // it does not say that the login of the clone is gone
	last                     func()                                // called before its last record
	private                  bool                                  // it has the login of a clone
	opens                    func(body map[string]any) pod.Message // what it says to a sealed value
}

func (e *end) kinds() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	var out []string
	for _, m := range e.got {
		k := m.Type
		if k == "set-mode" {
			k += ":" + m.Body["mode"].(string)
		}
		out = append(out, k)
	}
	return strings.Join(out, " ")
}

// sockets makes a pair that no other program inherits: a copy elsewhere would hide the end of a helper.
func sockets(t *testing.T, kind int) [2]int {
	t.Helper()
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, kind, 0)
	if err != nil {
		t.Fatal(err)
	}
	syscall.CloseOnExec(fds[0])
	syscall.CloseOnExec(fds[1])
	return fds
}

func socketPair(t *testing.T, kind int) (net.Conn, *os.File) {
	t.Helper()
	fds := sockets(t, kind)
	f := os.NewFile(uintptr(fds[0]), "ours")
	c, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	return c, os.NewFile(uintptr(fds[1]), "theirs")
}

func connPair(t *testing.T, kind int) (net.Conn, net.Conn) {
	t.Helper()
	a, f := socketPair(t, kind)
	b, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = b.Close() })
	return a, b
}

func newHelpers(t *testing.T) *helpers {
	h := &helpers{ends: map[string]*end{}}
	for name, c := range map[string]*pod.Conn{"netstack": &h.conns.Netstack, "proxy": &h.conns.Proxy, "injector": &h.conns.Injector} {
		e := &end{}
		c.Control, e.control = connPair(t, syscall.SOCK_STREAM)
		c.Records, e.records = connPair(t, syscall.SOCK_STREAM)
		if name == "netstack" {
			c.Frames, e.frames = connPair(t, syscall.SOCK_DGRAM)
		}
		h.ends[name] = e
		go e.serve()
	}
	if err := pod.Send(h.ends["proxy"].records, pod.CACertificate{Certificate: testCA(t)}); err != nil {
		t.Fatal(err)
	}
	return h
}

// control is a control message as it is on the wire.
type control struct {
	Type string
	Body map[string]any
}

func readControl(r io.Reader) (control, error) {
	var c control
	var head [4]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return c, err
	}
	b := make([]byte, binary.BigEndian.Uint32(head[:]))
	if _, err := io.ReadFull(r, b); err != nil {
		return c, err
	}
	return c, json.Unmarshal(b, &c)
}

func testCA(t *testing.T) string {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	form := &x509.Certificate{
		SerialNumber: big.NewInt(1), NotBefore: time.Now(), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, form, form, key.Public(), key)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

func (e *end) serve() {
	for {
		m, err := readControl(e.control)
		if err != nil {
			return
		}
		e.mu.Lock()
		e.got = append(e.got, m)
		silent, last, keeps, opens := e.silent, e.last, e.keeps, e.opens
		e.private = e.private || m.Body["cloneRules"] != nil
		wipes := e.private && !keeps && m.Type == "remove-rule"
		e.mu.Unlock()
		if wipes {
			_ = pod.Send(e.records, pod.CloneLoginGone{})
		}
		if m.Type == "line-config" {
			_ = pod.Send(e.records, pod.LineKey{Public: linePublic})
		}
		if m.Type == "make-sealing-key" {
			_ = pod.Send(e.records, pod.SealingKey{Public: standKey})
		}
		if m.Type == "set-rules" {
			number, _ := m.Body["number"].(float64)
			_ = pod.Send(e.records, pod.RulesSet{Number: uint64(number)})
		}
		if m.Type == "sealed-secret" && opens != nil {
			if answer := opens(m.Body); answer != nil {
				_ = pod.Send(e.records, answer)
			}
		}
		if m.Type == "stop" && !silent {
			if last != nil {
				last()
			}
			_ = pod.Send(e.records, pod.Connection{ // the last word of a helper
				ID: 1, StartTs: 1, Protocol: "tcp", Visibility: "metadata-only", Address: "192.0.2.1", Port: 1, Status: "blocked", Reason: "last",
			})
			_ = e.records.Close()
			return
		}
	}
}

// bench is a keeper with a stand-in guest and helpers.
type bench struct {
	core   *standCore
	p      *prober
	t      *testing.T
	k      *Keeper
	g      *guest
	h      *helpers
	dir    string
	cfg    Config
	cancel context.CancelFunc
	done   chan struct{}
	run    run.Run
	err    error
}

const request = `{"program":{"kind":"command","argv":["true"]},"interaction":"none","life":"task"}`

func newBench(t *testing.T, body string, g *guest, change func(*Config)) *bench {
	t.Helper()
	req, _, err := run.ParseRequest([]byte(body))
	if err != nil {
		t.Fatal(err)
	}
	keeperCert, keeperPin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	guestCert, guestPin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	b := &bench{t: t, g: g, h: newHelpers(t), core: &standCore{}, dir: t.TempDir() + "/run", done: make(chan struct{})}
	walls, p := testWalls(t)
	p.pin, b.p = keeperPin, p
	limits := run.DefaultLimits()
	limits.StopGrace, limits.Prepare, limits.EndLog, limits.RetryLog = time.Second, time.Minute, 2*time.Second, time.Second
	now := time.Now().UTC().Truncate(time.Millisecond)
	b.cfg = Config{
		Request: req,
		Run: run.Run{
			ID: "run_01ARYZ6S410000000000000000", State: run.Preparing, CreatedAt: run.Time{Time: now},
			CreatedBy: run.Actor{Kind: "key", ID: "k", VouchedBy: "cluster"}, Program: req.Program,
			Interaction: req.Interaction, Life: req.Life, Level: "container",
		},
		Identity: keeperCert, Guest: guestPin, Listener: ln, MAC: testMAC,
		Connect: func(context.Context) (*pod.Conns, error) { return &b.h.conns, nil },
		Walls:   walls, Blocked: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
		Core: b.core, Flush: 5 * time.Second, Dir: b.dir, LogBytes: 1 << 20, OutputBytes: 1 << 12, VolumeBytes: 1 << 30, MostMinutes: 60, Limits: limits, Resume: 5 * time.Second,
		OwnNode: "192.0.2.250", // another node than the machine's
	}
	if change != nil {
		change(&b.cfg)
	}
	if b.k, err = New(b.cfg); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(b.k.Close)
	if g.hello.Contract == 0 {
		g.hello.Contract = link.ContractVersion
	}
	g.t = t
	if g.files == nil { // a machine without any file
		g.files = func(_ *guest, _ link.Message, s *link.Stream) {
			tell(s, link.Failed{Code: link.FailedNotFound, Error: "there is no such path"})
		}
	}
	g.link, err = link.Guest(link.Config{Identity: guestCert, Peer: keeperPin}, func(ctx context.Context) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", ln.Addr().String())
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = g.link.Close() })
	ctx, cancel := context.WithCancel(context.Background())
	b.cancel = cancel
	p.tried = b.k.walls.Addresses
	go p.serve(ctx)
	// A run that still goes on writes into the folder that the test removes next.
	t.Cleanup(func() {
		cancel()
		select {
		case <-b.done:
		case <-time.After(time.Minute):
			t.Error("the run goes on after its test")
		}
	})
	go g.serve(ctx)
	go func() {
		defer close(b.done)
		b.run, b.err = b.k.Drive(ctx)
	}()
	return b
}

// until waits for the run to be in a state. The limit is far away: it only keeps a fault from hanging.
func (b *bench) until(s run.State) {
	b.t.Helper()
	limit := time.After(time.Minute)
	for {
		r, changed := b.k.Driver().Run()
		if r.State == s {
			return
		}
		if r.State.Ended() {
			b.t.Fatalf("the run is %s (%+v %+v), not %s", r.State, r.End, r.Failure, s)
		}
		select {
		case <-changed:
		case <-limit:
			b.t.Fatalf("the run stays %s", r.State)
		}
	}
}

// over waits for the end. The limit only keeps a fault from hanging.
func (b *bench) over() {
	b.t.Helper()
	select {
	case <-b.done:
	case <-time.After(time.Minute):
		b.t.Fatal("the run does not end")
	}
}

func (b *bench) ends(s run.State, why run.EndReason) {
	b.t.Helper()
	b.over()
	if b.run.State != s || b.run.End.Reason != why {
		b.t.Errorf("the run is %s for %s, not %s for %s: %v", b.run.State, b.run.End.Reason, s, why, b.err)
	}
}

func (b *bench) file(name string) string {
	b.t.Helper()
	c, err := os.ReadFile(b.dir + "/" + name)
	if err != nil {
		b.t.Fatal(err)
	}
	return string(c)
}

// passes says whether the valve lets packets through.
func passes(g *gateway) bool { return g.frames.pass.Load() }

// counted counts the packets that were read from a socket.
type counted struct {
	net.Conn
	reads atomic.Int32
}

func (c *counted) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if err == nil {
		c.reads.Add(1)
	}
	return n, err
}

// eventually waits for something that is on its way. The limit only keeps a fault from hanging.
func eventually(t *testing.T, what string, f func() bool) {
	t.Helper()
	for limit := time.Now().Add(time.Minute); !f(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(limit) {
			t.Fatalf("this does not come: %s", what)
		}
	}
}
