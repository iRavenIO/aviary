// Package agent is the session of aviary-guest with the host (spec 14.3,
// 14.5, amendment A1): it serves the guest's vsock ports, says hello on the
// control channel, sends a heartbeat every 2 seconds, runs the build
// messages and streams step output on the events channel.
//
// aviary-guest listens and aviaryd connects in (A1). Each port takes one
// host connection at a time and a new one only after the old one closed
// (plan ruling Q3). A connection from a peer that is not the host is
// refused. The listeners are injected: the vsock listener is task 26; tests
// use in-memory connections.
//
// In M1 the guest takes the build messages of spec 14.3 only. Run-VM
// messages are refused as unknown by proto, which closes the connection.
package agent

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/manifest"
	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
	"gitlab.com/koushamad/aviary/guest/linux/internal/provision"
)

// HeartbeatInterval is the time between two heartbeats (spec 11.4, 14.3).
const HeartbeatInterval = 2 * time.Second

// States the guest sends in a status message.
//
// Spec is silent: spec 14.3 lists ready and status but does not say when
// they are sent, and configureBuild, collectManifest and cleanImage have no
// answer of their own. Here ready answers a configureBuild that worked, and
// status answers every other outcome with one of these words. The details
// go to the console, which is in the build log (plan ruling R9).
const (
	StateConfigureFailed = "configureFailed"
	StateManifestFailed  = "manifestFailed"
	StateCleaned         = "cleaned"
	StateCleanFailed     = "cleanFailed"
)

// Limits of the session. Spec is silent on both.
const (
	// QueueLimit is how many host messages may wait while one runs. A host
	// that sends more is refused and its connection closed.
	QueueLimit = 64
	// HeldLimit is how many answers are kept while no control connection is
	// open. They go out after the hello of the next connection, so a step
	// that ends while the host reconnects is not lost. Beyond the limit the
	// oldest is dropped.
	HeldLimit = 16
)

// Config is what an Agent needs. Every function must be set.
type Config struct {
	// Version is the guest version sent in hello.
	Version string
	// Root stands for "/" when the hello reads its files: "/" in the guest,
	// a temporary folder in tests. Empty means "/".
	Root string
	// IsHost tells whether a connection's remote address is the host. The
	// vsock form accepts CID 2 only (task 26).
	IsHost func(net.Addr) bool
	// Steps runs provisionStep. Nil means a Runner with its defaults.
	Steps *provision.Runner
	// InstallCA installs the build's CA certificate on configureBuild.
	InstallCA func(ctx context.Context, certificate string) error
	// Manifest answers collectManifest.
	Manifest func(ctx context.Context) (proto.Manifest, error)
	// Clean answers cleanImage.
	Clean func(ctx context.Context, projectPath string) error
	// Poweroff powers the VM off. It is called once.
	Poweroff func(ctx context.Context) error
	// Heartbeat is the time between heartbeats. Zero means
	// HeartbeatInterval.
	Heartbeat time.Duration
	// Log receives one line per event worth a trace: the console. Nil
	// discards. Secrets never go here: no environment value and no script.
	Log io.Writer
	// Outbox keeps unacknowledged events. Nil means a new one with
	// proto.OutboxLimit.
	Outbox *proto.Outbox
}

// Agent is one guest's session with the host.
type Agent struct {
	cfg     Config
	root    string
	steps   *provision.Runner
	outbox  *proto.Outbox
	started time.Time
	beat    time.Duration
	seq     atomic.Int64
	served  atomic.Bool

	logMu sync.Mutex

	// replyMu guards the connection that takes answers and the answers
	// held without one. A slow write holds it, but never mu.
	replyMu sync.Mutex
	control *controlConn // the open control connection, after its hello
	held    []proto.GuestControl

	mu          sync.Mutex
	env         map[string]string
	poweringOff bool
	closing     bool
	conns       map[net.Conn]struct{}
	slots       map[uint32]bool

	jobs        chan proto.HostControl
	power       chan struct{}
	buildCtx    context.Context
	buildCancel context.CancelFunc
}

// New checks the configuration and returns an agent.
func New(cfg Config) (*Agent, error) {
	switch {
	case cfg.IsHost == nil:
		return nil, errors.New("agent: no host check")
	case cfg.InstallCA == nil, cfg.Manifest == nil, cfg.Clean == nil, cfg.Poweroff == nil:
		return nil, errors.New("agent: a build action is missing")
	}
	probe := proto.Hello{ProtocolNumber: proto.ProtocolNumber, GuestVersion: cfg.Version, OS: "x"}
	if err := probe.Validate(); err != nil {
		return nil, fmt.Errorf("agent: guest version %q: %w", cfg.Version, err)
	}
	a := &Agent{
		cfg:     cfg,
		root:    cfg.Root,
		steps:   cfg.Steps,
		outbox:  cfg.Outbox,
		started: time.Now(),
		beat:    cfg.Heartbeat,
		conns:   map[net.Conn]struct{}{},
		slots:   map[uint32]bool{},
		jobs:    make(chan proto.HostControl, QueueLimit),
		power:   make(chan struct{}, 1),
	}
	if a.root == "" {
		a.root = "/"
	}
	if a.steps == nil {
		a.steps = &provision.Runner{}
	}
	if a.outbox == nil {
		a.outbox = proto.NewOutbox(proto.OutboxLimit)
	}
	if a.beat <= 0 {
		a.beat = HeartbeatInterval
	}
	return a, nil
}

// ManifestFrom turns what the manifest package collects into the manifest
// message: each package with its architecture, each setuid or setgid file
// with its mode. v1 has no runtimes section (ADR 0006), so runtimeVersions
// is empty. The setuid and setgid flags of the collector are not sent: the
// host reads them from the mode.
func ManifestFrom(m manifest.Manifest) proto.Manifest {
	out := proto.Manifest{
		Packages:        make([]proto.ManifestPackage, 0, len(m.Packages)),
		RuntimeVersions: []proto.ManifestEntry{},
		SetuidFiles:     make([]proto.SetuidFile, 0, len(m.Setuid)),
	}
	for _, p := range m.Packages {
		out.Packages = append(out.Packages, proto.ManifestPackage{
			Name: p.Name, Version: p.Version, Architecture: p.Architecture,
		})
	}
	for _, f := range m.Setuid {
		out.SetuidFiles = append(out.SetuidFiles, proto.SetuidFile{Path: f.Path, Mode: f.Mode})
	}
	return out
}

// Serve serves the listeners until ctx ends, then closes them and every
// connection, stops a running step and returns. The map holds one listener
// per guest port; the control and events ports are required. The terminal
// and bulk ports carry nothing in M1: they are held so no other guest
// process can take them (A1), and a connection to them is closed. Serve runs
// once per agent.
func (a *Agent) Serve(ctx context.Context, listeners map[uint32]net.Listener) error {
	for port := range listeners {
		switch port {
		case proto.PortControl, proto.PortEvents, proto.PortTerminal, proto.PortBulk:
		default:
			return fmt.Errorf("agent: %d is not a guest port", port)
		}
	}
	if listeners[proto.PortControl] == nil || listeners[proto.PortEvents] == nil {
		return errors.New("agent: the control and events listeners are required")
	}
	if !a.served.CompareAndSwap(false, true) {
		return errors.New("agent: Serve runs once")
	}

	a.buildCtx, a.buildCancel = context.WithCancel(ctx)
	defer a.buildCancel()

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		a.work(ctx)
	}()
	for port, l := range listeners {
		wg.Add(1)
		go func() {
			defer wg.Done()
			a.accept(ctx, port, l)
		}()
	}

	<-ctx.Done()
	for _, l := range listeners {
		_ = l.Close()
	}
	a.mu.Lock()
	a.closing = true
	for c := range a.conns {
		_ = c.Close()
	}
	a.mu.Unlock()
	wg.Wait()
	return nil
}

func (a *Agent) logf(format string, args ...any) {
	if a.cfg.Log == nil {
		return
	}
	a.logMu.Lock()
	defer a.logMu.Unlock()
	_, _ = fmt.Fprintf(a.cfg.Log, "aviary-guest: "+format+"\n", args...)
}

func channelName(port uint32) string {
	switch port {
	case proto.PortControl:
		return "control"
	case proto.PortEvents:
		return "events"
	case proto.PortTerminal:
		return "terminal"
	case proto.PortBulk:
		return "bulk"
	}
	return fmt.Sprint(port)
}

// accept takes connections on one port until the listener closes.
func (a *Agent) accept(ctx context.Context, port uint32, l net.Listener) {
	var conns sync.WaitGroup
	defer conns.Wait()
	for {
		c, err := l.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			a.logf("%s channel: accept: %v", channelName(port), err)
			select {
			case <-ctx.Done():
				return
			case <-time.After(100 * time.Millisecond):
			}
			continue
		}
		if !a.cfg.IsHost(c.RemoteAddr()) {
			a.logf("%s channel: refused a connection from %v: not the host", channelName(port), c.RemoteAddr())
			_ = c.Close()
			continue
		}
		if !a.take(port, c) {
			a.logf("%s channel: refused a second host connection", channelName(port))
			_ = c.Close()
			continue
		}
		conns.Add(1)
		go func() {
			defer conns.Done()
			defer a.release(port, c)
			a.handle(ctx, port, c)
		}()
	}
}

// take holds the port's slot for c. False when another connection holds it.
func (a *Agent) take(port uint32, c net.Conn) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.slots[port] || a.closing {
		return false
	}
	a.slots[port] = true
	a.conns[c] = struct{}{}
	return true
}

// release closes c and frees the slot, in that order: a new connection is
// taken only after the old one has closed (A1).
func (a *Agent) release(port uint32, c net.Conn) {
	_ = c.Close()
	a.mu.Lock()
	defer a.mu.Unlock()
	delete(a.conns, c)
	a.slots[port] = false
}

func (a *Agent) handle(ctx context.Context, port uint32, c net.Conn) {
	switch port {
	case proto.PortControl:
		a.serveControl(ctx, c)
	case proto.PortEvents:
		a.serveEvents(c)
	default:
		a.logf("%s channel: carries nothing in M1; connection closed", channelName(port))
	}
}

// serveEvents attaches the connection to the outbox, which first sends again
// every event not yet acknowledged (spec 14.3), and applies the host's
// acknowledgements until the connection ends.
func (a *Agent) serveEvents(c net.Conn) {
	detach, err := a.outbox.Attach(c)
	if err != nil {
		a.logf("events channel: %v", err)
		return
	}
	defer detach()
	if err := a.outbox.ReadAcks(c); err != nil {
		a.logf("events channel: closed: %v", err)
	}
}
