// Package agent is the session of aviary-guest with the host: it serves the guest's vsock ports, says hello on the
// control channel, sends a heartbeat every 2 seconds, runs the build
// messages and streams step output on the events channel.
//
// aviary-guest listens and aviaryd connects in. Each port takes one
// host connection at a time and a new one only after the old one closed. A connection from a peer that is not the host is
// refused. The listeners are injected: the vsock listener is task 26; tests
// use in-memory connections.
//
// A VM is a build VM or a run VM, decided by its first message: configureBuild
// or configureRun. A build VM refuses the run messages and a run VM refuses
// the build messages, with a status of "refused". Messages proto does not know
// close the connection. A run VM has one
// agent per boot (package run), and the terminal port carries its terminal.
package agent

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/browser"
	"github.com/iRavenIO/aviary/guest/linux/internal/clean"
	"github.com/iRavenIO/aviary/guest/linux/internal/manifest"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/provision"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
	"github.com/iRavenIO/aviary/guest/linux/internal/sshgate"
)

// HeartbeatInterval is the time between two heartbeats.
const HeartbeatInterval = 2 * time.Second

// States the guest sends in a status message.
//
// Ready and status are listed messages, but nothing says when
// they are sent, and configureBuild, collectManifest and cleanImage have no
// answer of their own. Here ready answers a configureBuild that worked, and
// status answers every other outcome with one of these words. The details
// go to the console, which is in the build log.
const (
	StateConfigureFailed = "configureFailed"
	StateManifestFailed  = "manifestFailed"
	StateCleaned         = "cleaned"
	StateCleanFailed     = "cleanFailed"
	// StateRefused answers a message the VM's kind or state does not allow:
	// a run message in a build VM, a build message in a run VM, a second
	// configureRun.
	StateRefused = "refused"
	// StateStartFailed answers a startAgent that did not start the agent.
	StateStartFailed = "startAgentFailed"
	// StateRosettaFailed answers a configureRun in a VM whose Rosetta share
	// could not be set up. The run asked for it, so it does not start.
	StateRosettaFailed = "rosettaFailed"
	// StateAgentFormFailed answers a configureRun with no usable form of the
	// agent (protocol 19). Its hooks would be off, so the run does not start.
	StateAgentFormFailed = "agentFormFailed"
)

// Limits of the session. Nothing else settles all three.
const (
	// QueueLimit is how many host messages may wait while one runs. A host
	// that sends more is refused and its connection closed.
	QueueLimit = 64
	// HeldLimit is how many answers are kept that the host may not have
	// read: those written before the connection dropped and those made
	// while no control connection was open. They go out again after the
	// hello of the next connection, so a step that ends while the host
	// reconnects is not lost. Beyond the limit the
	// oldest is dropped; the host sees the gap in the answer numbers.
	HeldLimit = 16
	// RefusedPeerLog is how many refused connections from peers that are
	// not the host are logged one by one. After that only a count is
	// logged, at 10, 100, 1000 and so on, so a guest process that connects
	// in a loop cannot flood the console, which is part of the build log.
	RefusedPeerLog = 5

	// MaxSSHConnections is the most SSH connections the guest serves at once,
	// a second line behind the host's limit of four per run (Claude Desktop
	// opens several in parallel, and an old one may still be closing).
	MaxSSHConnections = 8
)

// Config is what an Agent needs. Every function must be set, except
// WaitNetwork.
type Config struct {
	// Version is the guest version sent in hello.
	Version string
	// Root stands for "/" when the hello reads its files: "/" in the guest,
	// a temporary folder in tests. Empty means "/".
	Root string
	// IsHost tells whether a connection's remote address is the host. The
	// vsock form accepts CID 2 only.
	IsHost func(net.Addr) bool
	// Steps runs provisionStep. Nil means a Runner with its defaults.
	Steps *provision.Runner
	// ServeSSH serves one SSH connection; nil means sshgate.Serve. Tests
	// replace it.
	ServeSSH func(ctx context.Context, c net.Conn) error
	// InstallCA installs the build's CA certificate on configureBuild.
	InstallCA func(ctx context.Context, certificate string) error
	// WaitNetwork waits, with its own bound, for the VM's network on
	// configureBuild, before the first step. Nil means no wait. An error
	// is logged and the build goes on: a build with no network step can
	// still succeed, and one that needs the network fails at its step with
	// the real reason in the build log.
	WaitNetwork func(ctx context.Context) error
	// Manifest answers collectManifest.
	Manifest func(ctx context.Context) (proto.Manifest, error)
	// Clean answers cleanImage.
	Clean func(ctx context.Context, projectPath string) error
	// SessionCheck is the session check of cleanImage on an image session
	// Nil means clean.Cleaner.CheckSession
	// on Root.
	SessionCheck func(ctx context.Context) (clean.SessionFindings, error)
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
	// Run serves the run messages and the terminal channel. Nil means this
	// guest is a build guest only and refuses them.
	Run *run.Runner
	// RosettaFault is why the Rosetta share this VM has could not be set up;
	// configureRun is refused with it. Nil: it works, or the VM has none.
	RosettaFault error
	// NewContainers makes the container watcher of a live run for the agent
	// user uid. Nil means run.NewContainerWatcher
	// on the user's Podman socket; tests inject a fake.
	NewContainers func(uid int, send func(proto.GuestControl) bool) Containers
	// Browser is the agent browser of a run. Nil
	// means this guest has none: a PortBrowser connection is closed and
	// nothing listens on the agent's endpoint.
	Browser Browser
	// BrowserListen opens the agent's browser endpoint. Nil means TCP on
	// browser.AgentAddress (127.0.0.1:9222).
	BrowserListen func() (net.Listener, error)
	// InstanceID is the guest instance id sent in hello. Empty means a new
	// random one, which is what a real guest uses: each start of
	// aviary-guest gets its own.
	InstanceID string
}

// Browser is what the agent needs of browser.Browser.
type Browser interface {
	ServeHost(ctx context.Context, c net.Conn)
	ServeAgent(ctx context.Context, l net.Listener, allowed func() bool) error
	Stop()
}

// Agent is one guest's session with the host.
type Agent struct {
	cfg      Config
	root     string
	steps    *provision.Runner
	outbox   *proto.Outbox
	started  time.Time
	beat     time.Duration
	seq      atomic.Int64
	served   atomic.Bool
	instance string
	refused  atomic.Int64 // connections refused from peers that are not the host

	browserEnded atomic.Bool // the run ended: the browser stopped for good

	logMu sync.Mutex

	// replyMu orders the writes of answers and guards the connection that
	// takes them. A slow write holds it, but never mu or answersMu.
	replyMu sync.Mutex
	control *controlConn // the open control connection, after its hello

	// answersMu guards the answers the host may not have read.
	answersMu   sync.Mutex
	answers     []heldAnswer
	answerCount int64 // the number of the last answer made

	mu          sync.Mutex
	env         map[string]string
	poweringOff bool
	kind        vmKind
	closing     bool
	conns       map[net.Conn]struct{}
	slots       map[uint32]bool
	sshOpen     int // SSH connections being served, at most MaxSSHConnections

	jobs  chan proto.HostControl
	power chan struct{}
	bulk  chan *bulkConn // a host connection to the bulk port, waiting for a transfer

	// accessMu guards accessWaits: the access requests sent to the host that
	// wait for their accessAnswer, by id.
	accessMu    sync.Mutex
	accessWaits map[string]chan proto.AccessAnswer
	restored    bool // a restoreState was taken; guarded by mu
	buildCtx    context.Context
	buildCancel context.CancelFunc

	// The containers of a live run; see containers in control.go.
	// mu guards these fields but containersLive.
	runUID           int
	runGID           int    // the agent user's group, for a moved download
	runMount         string // the run's project folder in the VM
	containers       Containers
	containersCtx    context.Context
	containersCancel context.CancelFunc
	containersEnded  bool
	containerActing  int
	containerActs    sync.WaitGroup
	// containersMu guards containersLive. A container frame is sent under
	// its read lock, so none goes out once stopContainers has taken it.
	containersMu   sync.RWMutex
	containersLive bool
}

// New checks the configuration and returns an agent.
func New(cfg Config) (*Agent, error) {
	switch {
	case cfg.IsHost == nil:
		return nil, errors.New("agent: no host check")
	case cfg.InstallCA == nil, cfg.Manifest == nil, cfg.Clean == nil, cfg.Poweroff == nil:
		return nil, errors.New("agent: a build action is missing")
	}
	probe := probeHello()
	probe.GuestVersion = cfg.Version
	if err := probe.Validate(); err != nil {
		return nil, fmt.Errorf("agent: guest version %q: %w", cfg.Version, err)
	}
	instance := cfg.InstanceID
	if instance == "" {
		instance = newInstanceID()
	}
	probe = probeHello()
	probe.GuestInstanceID = instance
	if err := probe.Validate(); err != nil {
		return nil, fmt.Errorf("agent: guest instance id %q: %w", instance, err)
	}
	if cfg.SessionCheck == nil {
		root := cfg.Root
		if root == "" {
			root = "/"
		}
		cleaner := &clean.Cleaner{Root: root}
		cfg.SessionCheck = func(context.Context) (clean.SessionFindings, error) { return cleaner.CheckSession() }
	}
	a := &Agent{
		cfg:      cfg,
		root:     cfg.Root,
		steps:    cfg.Steps,
		outbox:   cfg.Outbox,
		started:  time.Now(),
		beat:     cfg.Heartbeat,
		instance: instance,
		conns:    map[net.Conn]struct{}{},
		slots:    map[uint32]bool{},
		jobs:     make(chan proto.HostControl, QueueLimit),
		power:    make(chan struct{}, 1),
		bulk:     make(chan *bulkConn, 1),

		accessWaits: map[string]chan proto.AccessAnswer{},
	}
	if a.root == "" {
		a.root = "/"
	}
	if b, ok := cfg.Browser.(interface{ SetRun(browser.RunHooks) }); ok {
		b.SetRun(browser.RunHooks{Transfer: a.browserTransfer, Drop: a.dropBulk, Project: a.browserProject})
	}
	if cfg.Run != nil {
		// agentExited is an answer like the others: kept until the host has
		// read it.
		cfg.Run.OnExit(func(e proto.AgentExited) {
			// The run ends: no container frame after agentExited.
			a.stopContainers()
			a.stopBrowser()
			a.logf("agent exited: code %d, signal %d", e.Code, e.Signal)
			a.reply(e)
		})
		// permissionMode is unasked, like agentExited; the runner sends
		// only a known value, and only when it changed.
		cfg.Run.OnMode(func(m proto.PermissionMode) { a.reply(m) })
		// siftReport is unasked, unnumbered and never kept; the runner keeps
		// the sums when it cannot be sent and bounds the rate.
		cfg.Run.OnSift(a.sendSift)
		// sshAgentRequest is unasked, unnumbered and never kept.
		cfg.Run.OnSSHAgentRequest(a.sendSSHAgent)
		// accessRequest is unasked too; the runner waits for the answer.
		cfg.Run.OnAccessRequest(func(ctx context.Context, req proto.AccessRequest) (bool, string) {
			ans := a.forwardAccess(ctx, req)
			return ans.Allowed, ans.Grant
		})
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

// newInstanceID returns 16 random bytes as 32 lowercase hex digits.
func newInstanceID() string {
	b := make([]byte, 16)
	// crypto/rand.Read never fails on Linux; it panics rather than return
	// an error.
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// ManifestFrom turns what the manifest package collects into the manifest
// message: each package with its architecture, each setuid or setgid file
// with its mode. v1 has no runtimes section, so runtimeVersions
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
// port carries the run's terminal. The bulk port carries the saved agent
// state of a run VM, one transfer per connection (restoreState,
// collectState); in a build VM a
// connection to it is closed. Serve runs once per agent.
func (a *Agent) Serve(ctx context.Context, listeners map[uint32]net.Listener) error {
	for port := range listeners {
		switch port {
		case proto.PortControl, proto.PortEvents, proto.PortTerminal, proto.PortBulk, proto.PortShell,
			proto.PortForward, proto.PortSSH, proto.PortBrowser:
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

	if a.cfg.Browser != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			a.serveBrowserAgent(ctx)
		}()
	}

	<-ctx.Done()
	a.stopContainers()
	a.stopBrowser()
	for _, l := range listeners {
		_ = l.Close()
	}
	if n := a.refused.Load(); n > RefusedPeerLog && !isPowerOfTen(n) {
		a.logf("refused %d connections in all from peers that are not the host", n)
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
	case proto.PortShell:
		return "shell"
	case proto.PortForward:
		return "forward"
	case proto.PortSSH:
		return "ssh"
	case proto.PortBrowser:
		return "browser"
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
			a.refusedPeer(port, c.RemoteAddr())
			_ = c.Close()
			continue
		}
		if port == proto.PortShell || port == proto.PortForward {
			// The shell and forward ports take many connections at once; the
			// run limits them.
			if !a.track(c) {
				_ = c.Close()
				continue
			}
		} else if port == proto.PortSSH {
			// The ssh port takes many too, up to MaxSSHConnections.
			if !a.trackSSH(c) {
				a.logf("ssh channel: refused a host connection: %d are open", MaxSSHConnections)
				_ = c.Close()
				continue
			}
		} else if !a.take(port, c) {
			a.logf("%s channel: refused a second host connection", channelName(port))
			_ = c.Close()
			continue
		}
		conns.Add(1)
		go func() {
			defer conns.Done()
			switch port {
			case proto.PortShell, proto.PortForward:
				defer a.untrack(c)
			case proto.PortSSH:
				defer a.untrackSSH(c)
			default:
				defer a.release(port, c)
			}
			a.handle(ctx, port, c)
		}()
	}
}

// refusedPeer logs a refused connection from a peer that is not the host:
// the first RefusedPeerLog one by one, then a count at each power of ten.
func (a *Agent) refusedPeer(port uint32, addr net.Addr) {
	n := a.refused.Add(1)
	switch {
	case n < RefusedPeerLog:
		a.logf("%s channel: refused a connection from %v: not the host", channelName(port), addr)
	case n == RefusedPeerLog:
		a.logf("%s channel: refused a connection from %v: not the host; further ones are only counted",
			channelName(port), addr)
	case isPowerOfTen(n):
		a.logf("refused %d connections so far from peers that are not the host", n)
	}
}

func isPowerOfTen(n int64) bool {
	for n >= 10 && n%10 == 0 {
		n /= 10
	}
	return n == 1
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

// track records a connection of the shell port, which has no slot, so Serve
// closes it at the end. False once Serve is closing.
func (a *Agent) track(c net.Conn) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closing {
		return false
	}
	a.conns[c] = struct{}{}
	return true
}

// trackSSH records a connection of the ssh port. False once Serve is closing
// or MaxSSHConnections are open.
func (a *Agent) trackSSH(c net.Conn) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.closing || a.sshOpen >= MaxSSHConnections {
		return false
	}
	a.sshOpen++
	a.conns[c] = struct{}{}
	return true
}

// untrackSSH closes a connection of the ssh port and forgets it.
func (a *Agent) untrackSSH(c net.Conn) {
	_ = c.Close()
	a.mu.Lock()
	defer a.mu.Unlock()
	if _, ok := a.conns[c]; ok {
		delete(a.conns, c)
		a.sshOpen--
	}
}

// untrack closes a connection of the shell port and forgets it.
func (a *Agent) untrack(c net.Conn) {
	_ = c.Close()
	a.mu.Lock()
	defer a.mu.Unlock()
	delete(a.conns, c)
}

// release closes c and frees the slot, in that order: a new connection is
// taken only after the old one has closed.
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
	case proto.PortTerminal:
		if a.cfg.Run == nil || a.currentKind() != kindRun {
			a.logf("terminal channel: this VM has no run; connection closed")
			return
		}
		a.cfg.Run.Terminal(ctx, c)
	case proto.PortShell:
		// Before configureRun the runner itself refuses with a sentence; a build VM has no run and no shell. An image session
		// has root shells here.
		if a.cfg.Run == nil || a.currentKind() == kindBuild {
			a.logf("shell channel: this VM has no run; connection closed")
			return
		}
		a.cfg.Run.Shell(ctx, c)
	case proto.PortForward:
		// Before configureRun the runner refuses with a refused frame; a build VM and an image session have no run and
		// forward nothing.
		if k := a.currentKind(); a.cfg.Run == nil || k == kindBuild || k == kindSession {
			a.logf("forward channel: this VM has no run; connection closed")
			return
		}
		a.cfg.Run.Forward(ctx, c)
	case proto.PortSSH:
		// Only a run VM that configureRun gave an ssh section serves SSH;
		// the gate itself refuses before that.
		if a.cfg.Run == nil || a.currentKind() != kindRun {
			a.logf("ssh channel: this VM has no run; connection closed")
			return
		}
		serve := a.cfg.ServeSSH
		if serve == nil {
			serve = sshgate.Serve
		}
		_ = serve(ctx, c)
	case proto.PortBrowser:
		// Only a run has a browser, like the ssh port. After the run ended
		// the browser takes the profile save only.
		if a.cfg.Run == nil || a.cfg.Browser == nil || a.currentKind() != kindRun {
			a.logf("browser channel: this VM has no run; connection closed")
			return
		}
		a.cfg.Browser.ServeHost(ctx, c)
	case proto.PortBulk:
		if a.cfg.Run == nil || a.currentKind() != kindRun {
			a.logf("bulk channel: this VM has no run; connection closed")
			return
		}
		a.offerBulk(ctx, c)
	default:
		a.logf("%s channel: carries nothing yet; connection closed", channelName(port))
	}
}

// browserAllowed tells whether the browser may serve: in a run VM, until
// the run ends.
func (a *Agent) browserAllowed() bool {
	return !a.browserEnded.Load() && a.currentKind() == kindRun
}

// serveBrowserAgent serves the agent's browser endpoint until ctx ends. It
// listens in every VM but serves only while browserAllowed: the run is
// configured by control.go, and before it (or in a build VM) every request
// is refused. A failed listen is logged; the run goes on without a browser.
func (a *Agent) serveBrowserAgent(ctx context.Context) {
	listen := a.cfg.BrowserListen
	if listen == nil {
		listen = func() (net.Listener, error) { return net.Listen("tcp", browser.AgentAddress) }
	}
	l, err := listen()
	if err != nil {
		a.logf("browser: cannot listen: %v", err)
		return
	}
	if err := a.cfg.Browser.ServeAgent(ctx, l, a.browserAllowed); err != nil {
		a.logf("browser: %v", err)
	}
}

// browserTransfer runs the browser's profile transfer on the host's bulk
// connection.
func (a *Agent) browserTransfer(ctx context.Context, work func(rw io.ReadWriter) error) error {
	_, err := a.transfer(ctx, func(c net.Conn) (proto.BulkResult, error) {
		return proto.BulkResult{}, work(c)
	})
	return err
}

// browserProject is the run's project folder and the agent user, for a
// moved download; ok is false before configureRun.
func (a *Agent) browserProject() (dir string, uid, gid int, ok bool) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.runMount, a.runUID, a.runGID, a.runMount != ""
}

// stopBrowser stops the browser for good when the run ends.
func (a *Agent) stopBrowser() {
	if a.cfg.Browser != nil && a.browserEnded.CompareAndSwap(false, true) {
		a.cfg.Browser.Stop()
	}
}

// serveEvents attaches the connection to the outbox, which first sends again
// every event not yet acknowledged, and applies the host's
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

// StateTransferWait bounds one transfer of saved agent state: the wait for
// the host's bulk connection and the transfer on it. This gives the
// save 60 seconds; the restore gets the same.
const StateTransferWait = 60 * time.Second

// bulkConn is a host connection to the bulk port, held for one transfer.
type bulkConn struct {
	conn net.Conn
	done chan struct{} // closed when the transfer has ended
}

// offerBulk holds a bulk connection until a restoreState or a collectState
// takes it and its transfer ends, or until ctx ends. The connection closes
// after that (release), so each transfer has a connection of its own.
func (a *Agent) offerBulk(ctx context.Context, c net.Conn) {
	b := &bulkConn{conn: c, done: make(chan struct{})}
	select {
	case a.bulk <- b:
	default:
		// The port takes one connection at a time, so this does not happen.
		a.logf("bulk channel: a connection waits already; connection closed")
		return
	}
	select {
	case <-b.done:
	case <-ctx.Done():
	}
}

// takeBulk waits for the host's bulk connection, up to StateTransferWait.
func (a *Agent) takeBulk(ctx context.Context) (*bulkConn, error) {
	timer := time.NewTimer(StateTransferWait)
	defer timer.Stop()
	select {
	case b := <-a.bulk:
		return b, nil
	case <-timer.C:
		return nil, fmt.Errorf("no bulk connection came in %s", StateTransferWait)
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// dropBulk closes a bulk connection that waits for a transfer that will not
// run, so a later transfer does not read what the host meant for this one.
func (a *Agent) dropBulk() {
	select {
	case b := <-a.bulk:
		_ = b.conn.Close()
		close(b.done)
	default:
	}
}

// refuseState refuses a restoreState or a collectState.
func (a *Agent) refuseState(m proto.HostControl, why string) {
	a.dropBulk()
	a.refuse(m, why)
}

// transfer runs one transfer on the host's bulk connection. The connection
// has a deadline of StateTransferWait and closes when ctx ends (poweroff).
func (a *Agent) transfer(ctx context.Context, work func(net.Conn) (proto.BulkResult, error)) (proto.BulkResult, error) {
	b, err := a.takeBulk(ctx)
	if err != nil {
		return proto.BulkResult{}, err
	}
	defer close(b.done)
	_ = b.conn.SetDeadline(time.Now().Add(StateTransferWait))
	stop := context.AfterFunc(ctx, func() { _ = b.conn.Close() })
	defer stop()
	return work(b.conn)
}

// restoreState writes the saved agent state the host sends on the bulk
// channel into the agent's home, once per run, after configureRun and before
// startAgent. It answers status stateRestored; restoreFailed when its own
// work on the files failed, and restoreIncomplete when the stream from the
// host was not whole or did not come, with the reason
// on the console; refused when the run's state does not allow it.
func (a *Agent) restoreState(ctx context.Context, m proto.RestoreState) {
	if a.cfg.Run == nil || a.currentKind() != kindRun {
		a.refuseState(m, "this is not a run VM")
		return
	}
	a.mu.Lock()
	again := a.restored
	a.restored = true
	a.mu.Unlock()
	if again {
		a.refuseState(m, "the saved state was restored before")
		return
	}
	if err := a.cfg.Run.StateAllowed(true); err != nil {
		a.refuseState(m, err.Error())
		return
	}
	res, err := a.transfer(ctx, func(c net.Conn) (proto.BulkResult, error) {
		return a.cfg.Run.RestoreState(c)
	})
	if errors.Is(err, run.ErrRefused) {
		a.refuseState(m, err.Error())
		return
	}
	if err != nil {
		a.logf("restoreState failed: %v", err)
		// Only a failure of the guest's own work says the stored state is
		// bad. Anything else, no bulk connection included, may be the host's
		// channel, so the host keeps its state.
		state := proto.StateRestoreIncomplete
		if errors.Is(err, run.ErrRestoreWork) {
			state = proto.StateRestoreFailed
		}
		a.reply(proto.Status{State: state})
		return
	}
	a.logf("saved agent state restored: %d files, %d bytes", res.Files, res.Bytes)
	a.reply(proto.Status{State: proto.StateRestored})
}

// collectState sends the files below the persist entries on the bulk
// channel, after the agent has exited. It answers status
// stateCollected, or collectFailed with the reason on the console; refused
// when the run's state does not allow it.
func (a *Agent) collectState(ctx context.Context, m proto.CollectState) {
	if a.cfg.Run == nil || a.currentKind() != kindRun {
		a.refuseState(m, "this is not a run VM")
		return
	}
	if err := a.cfg.Run.StateAllowed(false); err != nil {
		a.refuseState(m, err.Error())
		return
	}
	res, err := a.transfer(ctx, func(c net.Conn) (proto.BulkResult, error) {
		return a.cfg.Run.CollectState(c)
	})
	if errors.Is(err, run.ErrRefused) {
		a.refuseState(m, err.Error())
		return
	}
	if err != nil {
		a.logf("collectState failed: %v", err)
		a.reply(proto.Status{State: proto.StateCollectFailed})
		return
	}
	a.logf("saved agent state sent: %d files, %d bytes, %d skipped", res.Files, res.Bytes, res.Skipped)
	a.reply(proto.Status{State: proto.StateCollected})
}

// forwardAccess sends req to the host and waits for its accessAnswer, until
// ctx ends. The guest never decides: no answer is not allowed. The wait is
// registered before the request is sent, so an answer cannot come first.
func (a *Agent) forwardAccess(ctx context.Context, req proto.AccessRequest) proto.AccessAnswer {
	ch := make(chan proto.AccessAnswer, 1)
	a.accessMu.Lock()
	if _, taken := a.accessWaits[req.ID]; taken {
		a.accessMu.Unlock()
		return proto.AccessAnswer{ID: req.ID}
	}
	a.accessWaits[req.ID] = ch
	a.accessMu.Unlock()
	defer func() {
		a.accessMu.Lock()
		delete(a.accessWaits, req.ID)
		a.accessMu.Unlock()
	}()
	a.logf("access request %s: %s %s", req.ID, req.Kind, req.Target)
	a.reply(req)
	select {
	case ans := <-ch:
		return ans
	case <-ctx.Done():
		return proto.AccessAnswer{ID: req.ID}
	}
}

// answerAccess hands the host's answer to the request that waits for it. An
// answer for no waiting request (unknown, late or a repeat) is dropped.
func (a *Agent) answerAccess(m proto.AccessAnswer) {
	a.accessMu.Lock()
	ch, ok := a.accessWaits[m.ID]
	delete(a.accessWaits, m.ID)
	a.accessMu.Unlock()
	if !ok {
		a.logf("access answer %s: no request waits for it, dropped", m.ID)
		return
	}
	ch <- m
}
