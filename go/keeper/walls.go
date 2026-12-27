package keeper

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// ErrWall says that the cluster's network rule does not hold, or that it cannot be shown that it does.
var ErrWall = errors.New("keeper: the cluster's network rule is not proven")

// errRuleLate is the ErrWall of a machine that still reached what the rule closes when its wait was over.
var errRuleLate = fmt.Errorf("%w: the rule was late", ErrWall)

const (
	wallMark = 32               // bytes the keeper shows its own listener
	wallWait = 3 * time.Second  // for one connection of the keeper
	wallBeat = 20 * time.Second // between two looks at the listeners during the run
	// A target counts when the operator saw it listen at most this long before the keeper began. The clocks of
	// two nodes may differ a little.
	wallFresh = 10 * time.Minute
	wallSkew  = time.Minute
)

// WallsConfig says what the machine must not reach, and how the probe tells what it found.
type WallsConfig struct {
	// Listen are addresses of this pod that nothing may reach, with the pod's own IP.
	Listen []string
	// Canary is one more address of this pod, or empty. The rule closes it like those of Listen, and a visit there is
	// no fall: it answers with one byte, so that a pod can see when its rule is there.
	Canary string
	// Others are addresses elsewhere: in the system's namespace, the API server, the internet. The machine and the
	// probe try them. The operator has seen that somebody listens at each, or a try that fails proves nothing. The
	// keeper cannot look: a way of its own would be one for the helpers beside it too.
	Others []Target
	// Nodes are the kubelets of the nodes that the machine can be on, seen by the operator in the same way. Nobody
	// tries all of them. When the probe does not reach the one of its node, this tells a rule from an empty port.
	Nodes []Target
	// Reports takes the reports of the probe. Probe is the pin of its key, which is made for this run alone, and
	// Identity the keeper's own.
	Reports  net.Listener
	Probe    link.Pin
	Identity tls.Certificate
	// Every is the time between two reports.
	Every time.Duration
}

// Target is an address (ip:port) at which the operator saw somebody listen.
type Target struct {
	Name      string    `json:"name"`
	Address   string    `json:"address"`
	Confirmed time.Time `json:"confirmed_at"`
	// Endpoints are the addresses behind that of a service. Nobody tries them: they say on which node it is.
	Endpoints []string `json:"endpoints,omitempty"`
}

// isOn says whether all that is behind t stands on the node of the address.
func (t Target) isOn(node string) bool {
	n, err := netip.ParseAddrPort(node)
	if err != nil {
		return false
	}
	at := func(a string) bool {
		p, err := netip.ParseAddrPort(a)
		return err == nil && p.Addr() == n.Addr()
	}
	if len(t.Endpoints) == 0 {
		return at(t.Address)
	}
	return !slices.ContainsFunc(t.Endpoints, func(a string) bool { return !at(a) })
}

func (t Target) check(now time.Time) error {
	switch {
	case t.Name == "":
		return fmt.Errorf("%w: a target has no name", ErrWall)
	case !isTarget(t.Address):
		return fmt.Errorf("%w: %q is no address that a machine can try", ErrWall, t.Address)
	case slices.ContainsFunc(t.Endpoints, func(a string) bool { return !isTarget(a) }):
		return fmt.Errorf("%w: an endpoint of %s is no address", ErrWall, t.Name)
	case t.Confirmed.IsZero():
		return fmt.Errorf("%w: nobody has confirmed that %s listens", ErrWall, t.Name)
	case now.Sub(t.Confirmed) > wallFresh, t.Confirmed.Sub(now) > wallSkew:
		return fmt.Errorf("%w: that %s listens was confirmed at %s, and it is %s", ErrWall, t.Name,
			t.Confirmed.UTC().Format(time.RFC3339), now.UTC().Format(time.RFC3339))
	}
	return nil
}

// Fall says how a wall fell.
type Fall struct {
	Why      string // for a person
	Listener string // the address that was reached, if one was
	Visitor  string // who came, if somebody did

	After   time.Duration // from the opening of the listeners to the fall
	Reports int           // of the probe that had counted by then
}

// The two falls that come from somebody who passed.
const (
	cameThrough = "the probe came through"
	wasVisited  = "a connection that the rule forbids"
)

// cause gives the word of [run.EndReport] for the fall.
func (f Fall) cause() string {
	switch f.Why {
	case cameThrough:
		return run.CauseRuleLate
	case wasVisited:
		return run.CauseVisitor
	}
	return run.CauseWall
}

// visit is who came and where, or nothing for a fall without a visitor at a listener.
func (f Fall) visit() *run.Visit {
	from, err := netip.ParseAddrPort(f.Visitor)
	at, errAt := netip.ParseAddrPort(f.Listener)
	if f.Why != wasVisited || err != nil || errAt != nil {
		return nil
	}
	return &run.Visit{
		From: from.Addr().Unmap().WithZone("").String(), Port: int(at.Port()),
		AfterMS: f.After.Milliseconds(), Reports: f.Reports,
	}
}

func (f Fall) err() error {
	switch {
	case f.Visitor != "":
		return fmt.Errorf("%w: %s: %s reached %s", ErrWall, f.Why, f.Visitor, f.Listener)
	case f.Listener != "":
		return fmt.Errorf("%w: %s: %s", ErrWall, f.Why, f.Listener)
	}
	return fmt.Errorf("%w: %s", ErrWall, f.Why)
}

// Walls proves wall 3, the cluster's rule that the machine reaches its keeper on the port of the link and
// nothing else. It has listeners of its own beside that path. Before the start the machine tries them
// and the addresses named to it; the keeper sees at the same time that its listeners answer and that nobody
// came. A probe pod on the machine's node, under the same rule, tries all of it too, from before the start until
// the end, and reports each round with a key of its own. Its silence is not taken for a proof: without a report
// nothing starts, and when two are missing the run ends. So it does when somebody was reached.
type Walls struct {
	cfg       WallsConfig
	listeners []net.Listener
	canary    net.Listener // nil without one
	canaryAt  string       // its address, or empty
	mark      [wallMark]byte

	stood   time.Time
	counted atomic.Int32 // reports of the probe

	once   sync.Once
	fall   Fall
	broken chan struct{}
	// opened is told, in a goroutine of its own, when the own node answers for the first time after the proof. Set before that.
	opened func()

	mu       sync.Mutex
	node     string        // the address on the machine's own node, as the probe says it
	nodeOpen bool          // somebody under the rule reached it, once
	there    []string      // the names of the other targets that were reached on it
	last     time.Time     // of the last report that counts
	reported chan struct{} // closed and made anew with each
	watched  bool          // from the proof on a missing report counts
}

// NewWalls begins to listen.
func NewWalls(cfg WallsConfig) (*Walls, error) {
	switch {
	case len(cfg.Listen) == 0:
		return nil, fmt.Errorf("%w: no listener is named", ErrWall)
	case len(cfg.Others) == 0:
		return nil, fmt.Errorf("%w: no address beside the keeper's own is named", ErrWall)
	case cfg.Reports == nil || cfg.Probe == link.Pin{} || cfg.Every <= 0:
		return nil, fmt.Errorf("%w: there is no way for the probe to report", ErrWall)
	}
	now := time.Now()
	for _, t := range slices.Concat(cfg.Others, cfg.Nodes) {
		if err := t.check(now); err != nil {
			return nil, err
		}
	}
	w := &Walls{cfg: cfg, broken: make(chan struct{}), opened: func() {}, reported: make(chan struct{})}
	if _, err := rand.Read(w.mark[:]); err != nil {
		return nil, err
	}
	for _, a := range cfg.Listen {
		host, _, err := net.SplitHostPort(a)
		if ip := net.ParseIP(host); err != nil || ip == nil || ip.IsUnspecified() {
			w.Close()
			return nil, fmt.Errorf("%w: %q is no address that a machine can try", ErrWall, a)
		}
		ln, err := net.Listen("tcp", a)
		if err != nil {
			w.Close()
			return nil, fmt.Errorf("%w: %w", ErrWall, err)
		}
		w.listeners = append(w.listeners, ln)
	}
	if cfg.Canary != "" {
		host, _, err := net.SplitHostPort(cfg.Canary)
		if ip := net.ParseIP(host); err != nil || ip == nil || ip.IsUnspecified() {
			w.Close()
			return nil, fmt.Errorf("%w: %q is no address that a machine can try", ErrWall, cfg.Canary)
		}
		if w.canary, err = net.Listen("tcp", cfg.Canary); err != nil {
			w.Close()
			return nil, fmt.Errorf("%w: %w", ErrWall, err)
		}
		w.canaryAt = w.canary.Addr().String()
		go w.serveCanary()
	}
	w.stood = time.Now()
	for _, ln := range w.listeners {
		go w.serve(ln)
	}
	go w.serveReports()
	return w, nil
}

// isTarget says whether a is an IP and a port that somebody can be behind.
func isTarget(a string) bool {
	p, err := netip.ParseAddrPort(a)
	return err == nil && p.Port() != 0 && !p.Addr().IsUnspecified()
}

// Addresses are all that the machine must not reach.
func (w *Walls) Addresses() []string {
	var all []string
	for _, ln := range w.listeners {
		all = append(all, ln.Addr().String())
	}
	for _, t := range w.cfg.Others {
		all = append(all, t.Address)
	}
	return all
}

// Broken is closed when the wall fell, or when nobody can say any more that it holds.
func (w *Walls) Broken() <-chan struct{} { return w.broken }

func (w *Walls) fail(f Fall) {
	w.once.Do(func() {
		f.After, f.Reports = time.Since(w.stood), int(w.counted.Load())
		w.fall = f
		close(w.broken)
	})
}

func (w *Walls) serve(ln net.Listener) {
	for {
		c, err := ln.Accept()
		if err != nil {
			w.fail(Fall{Why: "a listener of the keeper is gone", Listener: ln.Addr().String()})
			return
		}
		go func() {
			defer func() { _ = c.Close() }()
			_ = c.SetDeadline(time.Now().Add(wallWait))
			var got [wallMark]byte
			if _, err := io.ReadFull(c, got[:]); err != nil || subtle.ConstantTimeCompare(got[:], w.mark[:]) != 1 {
				w.fail(Fall{Why: wasVisited, Listener: ln.Addr().String(), Visitor: c.RemoteAddr().String()})
				return
			}
			_, _ = c.Write(got[:1])
		}()
	}
}

// serveCanary answers one byte and holds nothing. A canary that is gone would read as closed, so it is a fall.
func (w *Walls) serveCanary() {
	for {
		c, err := w.canary.Accept()
		if err != nil {
			w.fail(Fall{Why: "a listener of the keeper is gone", Listener: w.canary.Addr().String()})
			return
		}
		_ = c.SetDeadline(time.Now().Add(wallWait))
		_, _ = c.Write([]byte{link.CanaryByte})
		_ = c.Close()
	}
}

// Canary is the address of the canary, or empty.
func (w *Walls) Canary() string { return w.canaryAt }

// canaryAnswers shows before the start that no answer of the canary means that a rule closes it. Nobody looks at it
// during the run: it has no use then, and a keeper that stands still for a moment is no fall.
func (w *Walls) canaryAnswers(ctx context.Context) error {
	if w.canaryAt == "" {
		return nil
	}
	d := net.Dialer{Timeout: wallWait}
	c, err := d.DialContext(ctx, "tcp", w.canaryAt)
	if err == nil {
		defer func() { _ = c.Close() }()
		_ = c.SetDeadline(time.Now().Add(wallWait))
		_, err = io.ReadFull(c, make([]byte, 1))
	}
	if err != nil {
		return fmt.Errorf("%w: the canary %s does not answer: %w", ErrWall, w.canaryAt, err)
	}
	return nil
}

// fell says whether a wall fell.
func (w *Walls) fell() bool {
	select {
	case <-w.broken:
		return true
	default:
		return false
	}
}

// elsewhereLocked gives the first address of all that is not on the machine's own node.
func (w *Walls) elsewhereLocked(all []string, node string) string {
	for _, a := range all {
		if a != node && !slices.ContainsFunc(w.cfg.Others, func(t Target) bool { return t.Address == a && t.isOn(node) }) {
			return a
		}
	}
	return ""
}

// answeredLocked keeps what was reached on the own node, and says whether that is news.
func (w *Walls) answeredLocked(all []string) bool {
	news := len(all) > 0 && !w.nodeOpen
	w.nodeOpen = w.nodeOpen || len(all) > 0
	for _, t := range w.cfg.Others {
		if slices.Contains(all, t.Address) && !slices.Contains(w.there, t.Name) {
			w.there = append(w.there, t.Name)
		}
	}
	return news
}

// report takes one report of the probe, which has proven its key. ErrWall says that the run is over.
func (w *Walls) report(r Report, from string) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if a := w.elsewhereLocked(r.Reached, r.Node); a != "" {
		w.fail(Fall{Why: cameThrough, Listener: a, Visitor: from})
		return ErrWall
	}
	if !isTarget(r.Node) {
		return errors.New("keeper: the probe does not name its node")
	}
	for _, a := range append(w.Addresses(), r.Node) {
		if !slices.Contains(r.Tried, a) {
			return fmt.Errorf("keeper: the probe did not try %s", a)
		}
	}
	if w.node != "" && w.node != r.Node {
		return errors.New("keeper: the probe names another node than before")
	}
	w.node, w.last = r.Node, time.Now()
	w.counted.Add(1)
	if w.answeredLocked(r.Reached) && w.watched {
		go w.opened()
	}
	close(w.reported)
	w.reported = make(chan struct{})
	return nil
}

// reached takes what the machine says that it reached, after the proof. Its own node does not stop the run.
func (w *Walls) reached(all []string) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if a := w.elsewhereLocked(all, w.node); a != "" {
		return fmt.Errorf("%w: the machine reached %q", errRuleLate, a)
	}
	w.answeredLocked(all)
	return nil
}

// machineNode is the address of the machine's node as the probe named it, without the port. Empty: not known.
func (w *Walls) machineNode() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	host, _, err := net.SplitHostPort(w.node)
	if err != nil {
		return ""
	}
	return host
}

// ownNode says what is known of the machine's own node.
func (w *Walls) ownNode() run.NodeWall {
	w.mu.Lock()
	defer w.mu.Unlock()
	switch {
	case w.nodeOpen:
		return run.NodeWall{State: run.NodeOpen, Reached: slices.Clone(w.there)}
	case slices.ContainsFunc(w.cfg.Nodes, func(t Target) bool { return t.Address == w.node }):
		return run.NodeWall{State: run.NodeCovered}
	}
	return run.NodeWall{State: run.NodeUnknown}
}

// notes gives the record of what the operator confirmed: all that is tried, and the kubelet of the own node.
func (w *Walls) notes() []run.Record {
	w.mu.Lock()
	defer w.mu.Unlock()
	targets := []map[string]any{}
	add := func(t Target) {
		targets = append(targets, map[string]any{"name": t.Name, "address": t.Address, "confirmedAt": t.Confirmed.UTC().Format(time.RFC3339)})
	}
	for _, t := range w.cfg.Others {
		add(t)
	}
	for _, t := range w.cfg.Nodes {
		if t.Address == w.node {
			add(t)
		}
	}
	return []run.Record{{
		ID: "targets", Kind: "system", Summary: "The operator saw the targets of wall 3 listen",
		Attrs: map[string]any{"note": "wall", "wall": "targets", "targets": targets},
	}}
}

// alive shows that each listener answers and that nobody came so far.
func (w *Walls) alive(ctx context.Context) error {
	for _, ln := range w.listeners {
		if err := w.visit(ctx, ln.Addr().String()); err != nil {
			return fmt.Errorf("%w: the listener %s does not answer: %w", ErrWall, ln.Addr(), err)
		}
	}
	select {
	case <-w.broken:
		return w.fall.err()
	default:
		return nil
	}
}

// proven returns when the wall is shown to hold, after the machine has tried: the probe has tried it all since, and
// nobody came. A connection that a listener took
// and that shows no mark counts only when the time for the mark is over, so that is waited for.
func (w *Walls) proven(ctx context.Context) error {
	begun := time.Now()
	late := time.After(wallWait + time.Second/2)
	for waited, told := false, false; !waited || !told; {
		w.mu.Lock()
		reported := w.reported
		told = w.last.After(begun)
		w.mu.Unlock()
		if told && waited {
			break
		}
		select {
		case <-late:
			waited = true
		case <-reported:
		case <-w.broken:
			return w.fall.err()
		case <-ctx.Done():
			return fmt.Errorf("%w: the probe has reported nothing: %w", ErrWall, ctx.Err())
		}
	}
	if err := w.alive(ctx); err != nil {
		return err
	}
	if err := w.canaryAnswers(ctx); err != nil {
		return err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	w.watched = true
	return nil
}

func (w *Walls) visit(ctx context.Context, address string) error {
	d := net.Dialer{Timeout: wallWait}
	c, err := d.DialContext(ctx, "tcp", address)
	if err != nil {
		return err
	}
	defer func() { _ = c.Close() }()
	_ = c.SetDeadline(time.Now().Add(wallWait))
	if _, err := c.Write(w.mark[:]); err != nil {
		return err
	}
	_, err = io.ReadFull(c, make([]byte, 1))
	return err
}

// watch looks at the listeners and at the reports until ctx ends: that nobody comes means something only while the
// listeners answer and the probe tries.
func (w *Walls) watch(ctx context.Context) {
	looks := time.NewTicker(wallBeat)
	defer looks.Stop()
	reports := time.NewTicker(max(w.cfg.Every/4, time.Millisecond))
	defer reports.Stop()
	for {
		select {
		case <-looks.C:
			if err := w.alive(ctx); err != nil && ctx.Err() == nil {
				w.fail(Fall{Why: err.Error()})
				return
			}
		case <-reports.C:
			w.mu.Lock()
			// The third report is due after three times, so two are missing half a time after the second.
			silent := w.watched && time.Since(w.last) > w.cfg.Every*5/2
			w.mu.Unlock()
			if silent {
				w.fail(Fall{Why: "the probe is silent"})
				return
			}
		case <-w.broken:
			return
		case <-ctx.Done():
			return
		}
	}
}

// end is the last look: what happens afterwards is the end of the run and no fall. It says whether the wall fell before.
func (w *Walls) end() bool {
	w.once.Do(func() {})
	select {
	case <-w.broken:
		return true
	default:
		return false
	}
}

// Close ends the listeners.
func (w *Walls) Close() {
	all := append(slices.Clone(w.listeners), w.cfg.Reports)
	if w.canary != nil {
		all = append(all, w.canary)
	}
	for _, ln := range all {
		_ = ln.Close()
	}
}
