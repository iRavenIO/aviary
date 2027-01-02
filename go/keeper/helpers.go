package keeper

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/keeper/tunnel"
	"github.com/iRavenIO/aviary/go/run"
)

// ErrHelper says that a helper of the gateway is gone, or sent what it may not.
var ErrHelper = errors.New("keeper: a helper of the gateway is lost")

// helper is one helper as the keeper sees it.
type helper struct {
	name  string
	conn  pod.Conn
	done  chan struct{} // closed when its records ended
	count atomic.Int64  // of its records
	last  atomic.Bool   // they ended as they must, after its stop
}

// may says which records each helper sends. A helper reads bytes of the program, so one that was taken over
// must not speak for another.
var may = map[string]func(pod.Message) bool{
	"netstack": func(m pod.Message) bool {
		switch m.(type) {
		case pod.Connection, pod.DropCounters:
			return true
		}
		return false
	},
	"proxy": func(m pod.Message) bool {
		switch m.(type) {
		case pod.Connection, pod.Exchange, pod.Alert, pod.Event, pod.Capture, pod.SSHStream, pod.SSHSession, pod.ModelCallLimit, pod.ModelGatewayCeiling, pod.RulesSet:
			return true
		}
		return false
	},
	"injector": func(m pod.Message) bool {
		switch m.(type) {
		case pod.Connection, pod.Alert, pod.CloneLoginGone, pod.SealingKey, pod.SecretOpened, pod.RulesSet:
			return true
		}
		return false
	},
	"line": func(m pod.Message) bool {
		switch m.(type) {
		case pod.LineKey, pod.LineState:
			return true
		}
		return false
	},
}

const (
	// stopWait is how long the helpers may take for a word that ends the way out.
	stopWait = 2 * time.Second
	// quietWait is how long a helper that was stopped may give no record before the next one gets its stop. As long as its
	// records come, the keeper takes them: only the limit of the whole step ends that.
	quietWait = 5 * time.Second
)

// gateway is run.Gateway over the helpers. A helper that goes away before the end closes Down.
type gateway struct {
	connect func(context.Context) (*pod.Conns, error)
	// secrets are those of the request, and variables the placeholders that the last start made for them.
	secrets   []run.SecretRequest
	asked     []run.SecretRequest // the same as the client wrote them, which is what it seals to
	variables map[string]string
	tails     map[string]string // what the placeholder of a variable ends with, see agent.signInTails
	clone     []pod.Rule        // allow the clone of the run, from the start until cloned
	private   bool              // the injector has a login for it, which nobody else knows
	refusal   chan error        // gets one when the injector does not take a rule of the clone
	wiped     chan struct{}     // gets one when the injector says that the login is gone
	blocked   []netip.Prefix    // of the cluster: nodes, pods, services, the API server
	// exceptions are the services of the cluster that this run may reach, and closed what none of them opens.
	exceptions []Exception
	closed     []netip.Prefix
	ownAddress netip.Addr
	coreHost   string
	resolve    func(context.Context, string) ([]netip.Addr, error)
	countries  Countries
	walls      *Walls
	// record takes what a helper reports. An error is for the store to tell; the helper is not at fault.
	record func(helper string, m pod.Message)
	// fallen records that a wall fell while the program ran.
	fallen func(Fall)

	once      sync.Once
	why       error
	down      chan struct{}
	spend     sync.Once
	spent     chan struct{} // closed at the limit of model calls
	alone     bool          // nobody is there to raise a ceiling
	dear      sync.Once
	ceiling   chan struct{} // closed when the model gateway refuses more cost
	authority chan string   // the certificate of the run's own authority, once
	frames    *valve
	told      chan struct{} // closed when nothing about a wall is still to be recorded

	// talk is held by the one who writes to the helpers. A helper that takes nothing can hold it, so nobody waits
	// for it longer than his context, and nothing that closes the way out needs it.
	talk chan struct{}

	// sealed belongs to the one who holds talk, but for the two channels.
	sealed struct {
		public []byte // the key of the injector
		over   bool   // the injector got its configuration and takes no value any more
		keys   chan pod.SealingKey
		opened chan pod.SecretOpened
	}

	line *macLine

	numbered uint64       // the last set-rules, for the one who holds talk
	inForce  chan inForce // what the helpers answer to one

	mu      sync.Mutex // for what follows, and never held while something waits
	closing bool
	cut     bool // the run is cut off, and mode is what it comes back to
	conns   *pod.Conns
	all     []*helper // from the program outward
	tunnel  *tunnel.Tunnel
	mode    string
}

func newGateway(connect func(context.Context) (*pod.Conns, error), blocked []netip.Prefix, w *Walls, record func(string, pod.Message), fallen func(Fall)) *gateway {
	g := &gateway{
		inForce: make(chan inForce), line: newMacLine(nil),
		connect: connect, blocked: blocked, walls: w, record: record, fallen: fallen,
		down: make(chan struct{}), authority: make(chan string, 1), frames: &valve{},
		talk: make(chan struct{}, 1), resolve: lookup, told: make(chan struct{}), wiped: make(chan struct{}, 1), spent: make(chan struct{}), ceiling: make(chan struct{}), refusal: make(chan error, 1),
	}
	g.sealed.keys, g.sealed.opened = make(chan pod.SealingKey), make(chan pod.SecretOpened)
	go func() {
		defer close(g.told)
		select {
		case <-w.Broken():
			g.fail(w.fall.err())
			g.mu.Lock()
			started := g.mode != ""
			g.mu.Unlock()
			if started {
				g.fallen(w.fall)
			}
		case <-g.down:
		}
	}()
	return g
}

// fail tells the driver, and closes the way out for good. Neither waits for anybody.
func (g *gateway) fail(why error) {
	g.once.Do(func() {
		g.why = why
		// The valve first: who hears of the fault can rely on it that no packet passes any more.
		g.frames.end()
		close(g.down)
		// Packets do not pass any more. This ends also what the helpers hold open to the outside, long before the
		// program has taken its time to end.
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), stopWait)
			defer cancel()
			_ = g.Cut(ctx, true)
		}()
	})
}

// Down implements run.Gateway.
func (g *gateway) Down() <-chan struct{} { return g.down }

// Spent implements run.Gateway.
func (g *gateway) Spent() <-chan struct{} { return g.spent }

// Ceiling is closed when the model gateway refused a call because of the ceiling of the run. Another ceiling, such as that of a
// person for a day, ends only a run with nobody there: somebody can raise it, or wait.
func (g *gateway) Ceiling() <-chan struct{} { return g.ceiling }

func (g *gateway) hold(ctx context.Context) error {
	select {
	case g.talk <- struct{}{}:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("%w: one takes no message: %w", ErrHelper, ctx.Err())
	}
}

func (g *gateway) release() { <-g.talk }

func (g *gateway) isClosing() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.closing
}

// Open implements run.Gateway.
func (g *gateway) Open(ctx context.Context) error {
	c, err := g.connect(ctx)
	if err != nil {
		return err
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.closing {
		c.Close()
		return errors.New("keeper: the gateway is closed")
	}
	g.conns = c
	g.frames.join(c.Netstack.Frames)
	g.tunnel = tunnel.New(g.frames)
	go g.carry(g.tunnel)
	g.all = []*helper{
		{name: "netstack", conn: c.Netstack, done: make(chan struct{})},
		{name: "proxy", conn: c.Proxy, done: make(chan struct{})},
		{name: "injector", conn: c.Injector, done: make(chan struct{})},
	}
	if g.line.asked != nil {
		g.all = append(g.all, &helper{name: "line", conn: c.Line, done: make(chan struct{})})
	}
	for _, h := range g.all {
		go g.listen(h)
	}
	return nil
}

// gap says which helper did not give all its records. It waits for nothing.
func (g *gateway) gap() error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.mode == "" {
		return nil // nothing of the program went through them
	}
	for _, h := range g.all {
		if !h.last.Load() {
			return fmt.Errorf("%w: the last records of %s are missing", ErrHelper, h.name)
		}
	}
	return nil
}

// carry gives the packets of av-netstack to the machine until the socket is gone.
func (g *gateway) carry(t *tunnel.Tunnel) {
	err := t.Run()
	if !g.isClosing() {
		g.fail(fmt.Errorf("%w: the socket for packets: %w", ErrHelper, err))
	}
}

// listen takes the records of one helper until they end.
func (g *gateway) listen(h *helper) {
	defer close(h.done)
	r := pod.NewRecords(h.conn.Records)
	first := h.name == "proxy"
	for {
		m, err := r.Next()
		if err != nil {
			if !g.isClosing() || !errors.Is(err, io.EOF) {
				g.fail(fmt.Errorf("%w: %s: %w", ErrHelper, h.name, err))
				return
			}
			h.last.Store(true)
			return
		}
		if ca, ok := m.(pod.CACertificate); ok && first {
			first = false
			g.authority <- ca.Certificate
			continue
		}
		if first || !may[h.name](m) {
			g.fail(fmt.Errorf("%w: %s sent a record of the kind %s", ErrHelper, h.name, m.Type()))
			// Its records are still read, so that it does not hang, and none of them counts.
			_, _ = io.Copy(io.Discard, h.conn.Records)
			return
		}
		h.count.Add(1)
		if gone, is := m.(pod.CloneLoginGone); is {
			if gone.Refused != "" {
				select {
				case g.refusal <- noClone("a rule for it was refused: " + gone.Refused):
				default:
				}
				continue
			}
			select {
			case g.wiped <- struct{}{}:
			default:
			}
			continue
		}
		if g.answers(h, m) {
			continue
		}
		if _, is := m.(pod.ModelCallLimit); is {
			g.spend.Do(func() { close(g.spent) })
			continue
		}
		if g.heard(m) {
			continue
		}
		g.record(h.name, m)
	}
}

// heard takes the word of a model gateway about its ceilings.
func (g *gateway) heard(m pod.Message) bool {
	c, is := m.(pod.ModelGatewayCeiling)
	if is && (c.Of == "run" || g.alone) {
		g.dear.Do(func() { close(g.ceiling) })
	}
	return is
}

// answers takes what a helper says about keys and rules. Only who asked waits for it, so an answer that nobody asked
// for is a fault.
func (g *gateway) answers(h *helper, m pod.Message) bool {
	late := time.NewTimer(sealWait)
	defer late.Stop()
	switch v := m.(type) {
	case pod.SealingKey:
		select {
		case g.sealed.keys <- v:
			return true
		case <-late.C:
		case <-g.down:
			return true
		}
	case pod.LineState:
		g.line.up.Store(v.Up)
		return true
	case pod.LineKey:
		select {
		case g.line.keys <- v:
			return true
		case <-late.C:
		case <-g.down:
			return true
		}
	case pod.SecretOpened:
		select {
		case g.sealed.opened <- v:
			return true
		case <-late.C:
		case <-g.down:
			return true
		}
	case pod.RulesSet:
		select {
		case g.inForce <- inForce{h.name, v.Number}:
			return true
		case <-late.C:
		case <-g.down:
			return true
		}
	default:
		return false
	}
	g.fail(fmt.Errorf("%w: %s sent a record of the kind %s that nobody asked for", ErrHelper, h.name, m.Type()))
	return true
}

// Authority returns the certificate that the machine must trust.
func (g *gateway) Authority(ctx context.Context) (string, error) {
	select {
	case c := <-g.authority:
		return c, nil
	case <-g.down:
		return "", g.why
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func noClone(why string) error {
	return &run.Error{Code: run.PolicyRefused, Message: "The repository of the run cannot be cloned: " + why + "."}
}

// Start implements run.Gateway. The injector comes first and av-netstack last, so nothing of the program
// meets a helper that has no rules yet.
func (g *gateway) Start(ctx context.Context, t run.Terms) error {
	start, err := startMessage(t)
	if err != nil {
		return err
	}
	for _, r := range g.clone { // av-netstack answers for the names of the whole run
		if !slices.Contains(start.Names, r.Host) {
			start.Names = append(start.Names, r.Host)
		}
	}
	deny, _ := t.Settings[keyDeny].([]string)
	secrets, err := planOf(g.secrets, g.tails, start.Mode, start.Policy.Rules, deny)
	if err != nil {
		return err
	}
	// The proxy and the injector decide on the marked rules; av-netstack has no use for them.
	plain := start
	start.Policy.Rules = secrets.rules
	// What the policy blocks holds for every request, also for one to an exception.
	denied, _ := t.Settings[keyBlock].([]netip.Prefix)
	codes, _ := t.Settings[keyCountry].([]string)
	abroad, err := g.countries.of(codes)
	if err != nil {
		return err
	}
	blocks := blockMessages(slices.Concat(g.blocked, denied), abroad)
	total := 0
	for _, b := range blocks {
		total += len(b.Ranges)
	}
	if err := g.hold(ctx); err != nil {
		return err
	}
	defer g.release()
	g.sealed.over = true
	g.mu.Lock()
	conns, closing := g.conns, g.closing
	g.mu.Unlock()
	if conns == nil || closing {
		return errors.New("keeper: the gateway is not open")
	}
	config := pod.InjectorConfig{BlockRanges: total, Given: secrets.given}
	for _, r := range g.clone {
		if g.private {
			config.CloneRules = append(config.CloneRules, r.ID)
		}
	}
	if len(g.exceptions) > 0 {
		for _, e := range g.exceptions {
			config.Exceptions = append(config.Exceptions, pod.Exception{Host: e.Host, Port: e.Port})
		}
		if config.Closed, err = g.stayClosed(ctx, denied); err != nil {
			return err
		}
		if err := config.Validate(); err != nil {
			return fmt.Errorf("keeper: the exceptions of the cluster: %w", err)
		}
	}
	injector := []pod.Message{config}
	for _, b := range blocks {
		injector = append(injector, b)
	}
	first := []pod.Message{start}
	for _, r := range g.clone {
		first = append(first, pod.AllowRule{Rule: r})
	}
	if err := send(ctx, conns.Injector.Control, append(injector, first...)...); err != nil {
		return fmt.Errorf("the injector: %w", err)
	}
	if err := send(ctx, conns.Proxy.Control, first...); err != nil {
		return fmt.Errorf("the proxy: %w", err)
	}
	if err := send(ctx, conns.Netstack.Control, plain); err != nil {
		return fmt.Errorf("the netstack: %w", err)
	}
	g.mu.Lock()
	g.mode, g.variables = start.Mode, secrets.variables
	g.mu.Unlock()
	return g.reopen()
}

// cloned takes the rules of the clone away. The proxy comes first, since it decides first. With a login it returns only
// when the injector has said that it is gone, so the program does not start beside it.
func (g *gateway) cloned(ctx context.Context) error {
	all := make([]pod.Message, 0, len(g.clone))
	for _, r := range g.clone {
		all = append(all, pod.RemoveRule{ID: r.ID})
	}
	if err := g.hold(ctx); err != nil {
		return err
	}
	defer g.release()
	g.mu.Lock()
	conns := g.conns
	g.mu.Unlock()
	if conns == nil {
		return errors.New("keeper: the gateway is not open")
	}
	if err := errors.Join(send(ctx, conns.Proxy.Control, all...), send(ctx, conns.Injector.Control, all...)); err != nil || !g.private {
		return err
	}
	select {
	case <-g.wiped:
		return nil
	case <-g.down:
		return g.why
	case <-ctx.Done():
		return fmt.Errorf("%w: injector does not say that the login of the clone is gone: %w", ErrHelper, ctx.Err())
	}
}

// send writes messages to a helper. A helper that does not read cannot hold the keeper longer than ctx.
func send(ctx context.Context, c net.Conn, all ...pod.Message) error {
	// After a deadline the helper may have a part of a message, so the deadline stays and nothing follows.
	defer context.AfterFunc(ctx, func() { _ = c.SetWriteDeadline(time.Unix(1, 0)) })()
	for _, m := range all {
		if err := pod.Send(c, m); err != nil {
			return err
		}
	}
	return ctx.Err()
}

// placeholders are the variables of the program that stand for a secret. They are there after Start.
func (g *gateway) placeholders() map[string]string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.variables
}

// reopen lets packets pass, unless a part is lost.
func (g *gateway) reopen() error {
	g.frames.set(true) // after an end it stays closed
	select {
	case <-g.down:
		return g.why
	default:
		return nil
	}
}

// Cut implements run.Gateway. The packets stop first, in both directions, and that waits for nobody. Then the
// mode is blocked, so that the proxy and the injector take no request that was already on its way.
func (g *gateway) Cut(ctx context.Context, cut bool) error {
	if cut {
		g.frames.set(false)
	}
	if err := g.hold(ctx); err != nil {
		return err
	}
	defer g.release()
	g.mu.Lock()
	conns, mode, closing := g.conns, g.mode, g.closing
	g.cut = cut
	g.mu.Unlock()
	if conns == nil || closing || mode == "" {
		return errors.New("keeper: the gateway has not started")
	}
	if cut {
		mode = pod.ModeBlocked
	}
	msg := pod.SetMode{Mode: mode, AgentRules: []pod.Rule{}}
	var all error
	for _, c := range []net.Conn{conns.Injector.Control, conns.Proxy.Control, conns.Netstack.Control} {
		all = errors.Join(all, send(ctx, c, msg)) // one that is gone does not keep the others open
	}
	if all != nil || cut {
		return all
	}
	return g.reopen()
}

// Close implements run.Gateway. It returns when each helper has given its last records, or when ctx ends: then
// the connections are closed under whatever still uses them. The stop goes to the outermost helper first, and
// the next one gets it when that one has ended: av-injector and av-proxy take it for a fault when their neighbour on the
// side of the program goes away before they are done.
func (g *gateway) Close(ctx context.Context) error {
	g.mu.Lock()
	first := !g.closing
	g.closing = true
	all, conns := g.all, g.conns
	g.mu.Unlock()
	g.frames.end()
	fell := g.walls.end() // nothing passes any more, and what the machine does at its end is no fall
	if conns == nil || !first {
		return nil
	}
	if fell {
		select {
		case <-g.told: // the record of it stands before the end of the run
		case <-ctx.Done():
		}
	}
	defer conns.Close()
	var problems []error
	err := g.hold(ctx)
	if err == nil {
		defer g.release()
	}
	problems = append(problems, err)
	for _, h := range slices.Backward(all) {
		if err == nil {
			one, enough := context.WithTimeout(ctx, stopWait)
			_ = send(one, h.conn.Control, pod.Stop{}) // one that is gone takes no message, and its records have ended
			enough()
		}
		if !h.ended(ctx) {
			problems = append(problems, fmt.Errorf("%w: %s did not end in time", ErrHelper, h.name))
		}
	}
	select {
	case <-g.down:
		problems = append(problems, g.why)
	default:
	}
	return errors.Join(problems...)
}

// ended waits for the last record, as long as records come.
func (h *helper) ended(ctx context.Context) bool {
	for {
		seen := h.count.Load()
		select {
		case <-h.done:
			return true
		case <-ctx.Done():
			return false
		case <-time.After(quietWait):
			if h.count.Load() == seen {
				return false
			}
		}
	}
}

// Tunnel returns the carrier of the machine's packets, or nil before Open.
func (g *gateway) Tunnel() *tunnel.Tunnel {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.tunnel
}

// valve is the socket for frames with a tap. It lets packets pass from the start on, but not while the run is
// cut off or the log is in danger. A closed one drops the packets of both directions, as a network without a way
// does. Closing it never waits for a packet that av-netstack does not take: a deadline that has passed ends that
// write, and lets no later one begin.
type valve struct {
	pass    atomic.Bool
	dropped atomic.Int64

	mu         sync.Mutex // never held by a packet
	conn       net.Conn
	open, sick bool // what the driver says, and what the store says
	over       bool
}

func (v *valve) turn(change func()) {
	v.mu.Lock()
	defer v.mu.Unlock()
	change()
	pass := v.open && !v.sick && !v.over
	if pass == v.pass.Load() {
		return
	}
	limit := time.Unix(1, 0)
	if pass {
		limit = time.Time{}
	}
	v.pass.Store(pass)
	if v.conn != nil {
		_ = v.conn.SetWriteDeadline(limit)
	}
}

func (v *valve) set(open bool) { v.turn(func() { v.open = open }) }

// logLost follows the store. It comes before the driver knows.
func (v *valve) logLost(sick bool) { v.turn(func() { v.sick = sick }) }

// end closes the valve for good.
func (v *valve) end() { v.turn(func() { v.over = true }) }

func (v *valve) join(c net.Conn) {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.conn = c
}

func (v *valve) socket() net.Conn {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.conn
}

// Write returns after the frame was taken or dropped.
func (v *valve) Write(b []byte) (int, error) {
	if !v.pass.Load() {
		v.dropped.Add(1)
		return len(b), nil
	}
	n, err := v.socket().Write(b)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		v.dropped.Add(1)
		return len(b), nil
	}
	return n, err
}

func (v *valve) Read(b []byte) (int, error) {
	c := v.socket()
	for {
		n, err := c.Read(b)
		if err != nil || v.pass.Load() {
			return n, err
		}
		v.dropped.Add(1)
	}
}

// Close closes the socket.
func (v *valve) Close() error { return v.socket().Close() }
