// Command av-netstack is the network stack of one VM.
//
// aviaryd starts it through the helper supervisor and passes four inherited
// descriptors, each by number:
//
//   - --vm-fd: the host end of the VM's datagram socket pair, one Ethernet
//     frame per datagram;
//   - --proxy-fd: a Unix stream socket to av-proxy, over which each TCP stream
//     the gateway takes is handed off with its own socket (package handoff);
//   - --control-fd: control messages from aviaryd (start, then stop);
//   - --record-fd: records to aviaryd (connection, drop-counters).
//
// It opens no file and no listening socket of its own, so its sandbox
// profile can deny file and network access.
//
// Usage: av-netstack --vm-fd 3 --proxy-fd 4 --control-fd 5 --record-fd 6
// --mac 02:xx:xx:xx:xx:xx
//
// In a cluster's keeper pod it gets --pair-dir and the users of its peers in
// place of the descriptors (package podmode).
//
// It writes JSON lines to standard error. It exits with status 0
// after a stop message or SIGTERM, and with status 1 when the VM's link, the
// control channel or the record channel fails, when the first control message
// is not start, or when the aviaryd that started it has gone.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/dnsgate"
	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/netstack"
	"github.com/iRavenIO/aviary/gateway/internal/netstack/handoff"
	"github.com/iRavenIO/aviary/gateway/internal/pairsock"
	"github.com/iRavenIO/aviary/gateway/internal/podmode"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
	"github.com/sirupsen/logrus"
)

const (
	name    = "av-netstack"
	version = "0.0.0"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	ctx, cancel := context.WithCancelCause(ctx)
	code := run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	cancel(nil)
	stop()
	os.Exit(code)
}

var (
	// errParentGone ends the netstack when aviaryd has gone.
	errParentGone = errors.New("aviaryd, which started av-netstack, has gone")
	// errStopped ends the netstack after a stop message.
	errStopped = errors.New("stopped by aviaryd")
)

// parentPoll is how often the parent is checked. One second.
const parentPoll = time.Second

// countersEvery is how often changed drop counters are sent.
// One second.
const countersEvery = time.Second

// flushWait bounds the wait for the last records at exit.
// Five seconds.
const flushWait = 5 * time.Second

// watchParent calls gone once when the parent process changes, until ctx is
// done. A read on a datagram socket does not end when its peer closes, so a
// netstack whose aviaryd died would otherwise run for ever: aviaryd stops it
// with SIGTERM before it closes the VM's end, but a dead aviaryd cannot.
func watchParent(ctx context.Context, getppid func() int, every time.Duration, gone func()) {
	first := getppid()
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		if getppid() != first || first == 1 {
			gone()
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// descriptors are the four inherited descriptors, by number.
type descriptors struct {
	vm, proxy, control, record int
}

func (d descriptors) check() error {
	seen := map[int]string{}
	for _, f := range []struct {
		flag string
		fd   int
	}{{"--vm-fd", d.vm}, {"--proxy-fd", d.proxy}, {"--control-fd", d.control}, {"--record-fd", d.record}} {
		if f.fd < 3 {
			return fmt.Errorf("%s must be a descriptor of 3 or above", f.flag)
		}
		if other, ok := seen[f.fd]; ok {
			return fmt.Errorf("%s and %s are the same descriptor", other, f.flag)
		}
		seen[f.fd] = f.flag
	}
	return nil
}

// channels are the four connections of the netstack, however it got them.
type channels struct {
	vm               net.Conn
	proxy            *net.UnixConn
	control, records io.ReadWriteCloser
}

func (c channels) close() {
	_, _, _, _ = c.vm.Close(), c.proxy.Close(), c.control.Close(), c.records.Close()
}

// named takes the connections opened over named sockets.
func named(set *pairsock.Set) channels {
	return channels{
		vm:      set.Take(pairsock.Keeper, pairsock.Frames),
		proxy:   set.Take(pairsock.Proxy, pairsock.Streams),
		control: set.Take(pairsock.Keeper, pairsock.Control),
		records: set.Take(pairsock.Keeper, pairsock.Records),
	}
}

// inherited takes the descriptors aviaryd passed. It logs what is wrong with
// them and closes those it has taken.
func inherited(d descriptors, logger *slog.Logger) (_ channels, ok bool) {
	var closers []io.Closer
	defer func() {
		if !ok {
			for _, c := range closers {
				_ = c.Close()
			}
		}
	}()
	vm, err := vmConn(d.vm)
	if err != nil {
		logger.Error("cannot use the VM's socket", "fd", d.vm, "reason", err.Error())
		return channels{}, false
	}
	closers = append(closers, vm)
	proxy, err := proxyConn(d.proxy)
	if err != nil {
		logger.Error("cannot use the socket to av-proxy", "fd", d.proxy, "reason", err.Error())
		return channels{}, false
	}
	closers = append(closers, proxy)
	control, err := channel(d.control, "control")
	if err != nil {
		logger.Error("cannot use the control descriptor", "fd", d.control, "reason", err.Error())
		return channels{}, false
	}
	closers = append(closers, control)
	records, err := channel(d.record, "records")
	if err != nil {
		logger.Error("cannot use the record descriptor", "fd", d.record, "reason", err.Error())
		return channels{}, false
	}
	return channels{vm: vm, proxy: proxy, control: control, records: records}, true
}

// run is the whole command. It returns the exit status.
func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	logger := slog.New(slog.NewJSONHandler(stderr, nil)).With("helper", name)
	// The library's own lines go to standard error as JSON too.
	logrus.SetOutput(stderr)
	logrus.SetFormatter(&logrus.JSONFormatter{})

	flags := flag.NewFlagSet(name, flag.ContinueOnError)
	flags.SetOutput(stderr)
	var d descriptors
	flags.IntVar(&d.vm, "vm-fd", -1, "inherited datagram socket to the VM")
	flags.IntVar(&d.proxy, "proxy-fd", -1, "inherited Unix stream socket to av-proxy")
	flags.IntVar(&d.control, "control-fd", -1, "inherited descriptor carrying control messages")
	flags.IntVar(&d.record, "record-fd", -1, "inherited descriptor taking records")
	mac := flags.String("mac", "", "the VM's MAC address, for the static lease")
	showVersion := flags.Bool("version", false, "print the version and exit")
	pod := podmode.Register(flags, pairsock.Netstack)
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if *showVersion {
		_, _ = fmt.Fprintln(stdout, name+" "+version)
		return 0
	}
	if flags.NArg() != 0 {
		logger.Error("unexpected arguments", "arguments", flags.Args())
		return 2
	}
	if err := pod.Check(flags); err != nil {
		logger.Error("bad arguments", "reason", err.Error())
		return 2
	}
	if !pod.On() {
		if err := d.check(); err != nil {
			logger.Error("bad descriptors", "reason", err.Error())
			return 2
		}
	}

	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	var ch channels
	if pod.On() {
		// The keeper is no parent of this process. Its socket for frames
		// keeps a connection, so its end shows there and on the control
		// channel.
		set, err := pod.Start(ctx)
		if errors.Is(err, podmode.ErrStopped) {
			return stopped(ctx, logger)
		}
		if err != nil {
			logger.Error("cannot start in the pod", "reason", err.Error())
			return 1
		}
		ch = named(set)
	} else {
		go watchParent(ctx, os.Getppid, parentPoll, func() { cancel(errParentGone) })
		var ok bool
		if ch, ok = inherited(d, logger); !ok {
			return 1
		}
	}
	defer ch.close()
	vm, proxy, control, records := ch.vm, ch.proxy, ch.control, ch.records

	// Until start arrives there is nothing to serve. A signal or a dead
	// parent closes the control descriptor, which ends the read.
	go func() {
		<-ctx.Done()
		_ = control.Close()
	}()
	cr := wire.NewReader(control)
	start, err := readStart(cr)
	if err != nil {
		if ctx.Err() != nil {
			return stopped(ctx, logger)
		}
		logger.Error("no start message", "reason", err.Error())
		return 1
	}
	allow, err := netcheck.ParseAllowPrivate(start.Policy.AllowPrivate)
	if err != nil {
		logger.Error("the start message's allowPrivate is invalid", "reason", err.Error())
		return 1
	}

	n, err := netstack.New(netstack.Config{GuestMAC: *mac, Logger: logger})
	if err != nil {
		logger.Error("cannot build the netstack", "reason", err.Error())
		return 1
	}
	rec := netstack.NewRecorder(n.Counters(), 0)
	dnsGate := dnsgate.New(nil)
	names := startPolicy(start)
	restrictNames(dnsGate, start.Mode, names)
	gw, err := netstack.Install(n, netstack.GatewayConfig{
		DNS:          dnsGate,
		Proxy:        handoff.NewSender(proxy),
		Records:      rec.Send,
		AllowPrivate: allow,
		// With av-proxy's end gone no stream can leave the VM any more:
		// the run ends with an error, so aviaryd sees it. A
		// passing send failure refuses only its own stream.
		ProxyDown: func(err error) { cancel(fmt.Errorf("the channel to av-proxy is gone: %w", err)) },
	})
	if err != nil {
		logger.Error("cannot install the gateway", "reason", err.Error())
		return 1
	}

	recDone := make(chan error, 1)
	go func() { recDone <- rec.Run(context.Background(), records) }()
	go func() { cancel(controlLoop(cr, dnsGate, names)) }()
	go func() {
		t := time.NewTicker(countersEvery)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				if dc, changed := gw.DropCounters(); changed {
					rec.Send(dc)
				}
			}
		}
	}()
	var recErr error
	serveDone := make(chan error, 1)
	go func() { serveDone <- n.Serve(ctx, vm) }()
	logger.Info("ready", "version", version, "pid", os.Getpid(), "mode", start.Mode, "limits", gw.Limits().String())

	var serveErr error
	select {
	case serveErr = <-serveDone:
	case recErr = <-recDone:
		cancel(fmt.Errorf("the record channel failed: %w", recErr))
		serveErr = <-serveDone
	}
	gw.Close()
	gw.Wait()
	// The last counters always go out, so aviaryd has the run's totals.
	dc, _ := gw.DropCounters()
	rec.Send(dc)
	rec.Close()
	if recErr == nil {
		select {
		case recErr = <-recDone:
		case <-time.After(flushWait):
			recErr = errors.New("the record channel did not take the last records in time")
		}
	}
	if recErr != nil {
		logger.Error("records lost", "reason", recErr.Error())
		return 1
	}
	if ctx.Err() != nil {
		return stopped(ctx, logger)
	}
	reason := "the VM's link ended"
	if serveErr != nil {
		reason = serveErr.Error()
	}
	logger.Error("link ended", "reason", reason)
	return 1
}

// stopped reports why ctx ended and returns the exit status.
func stopped(ctx context.Context, logger *slog.Logger) int {
	cause := context.Cause(ctx)
	if cause == nil || errors.Is(cause, context.Canceled) || errors.Is(cause, errStopped) {
		logger.Info("stopped")
		return 0
	}
	logger.Error("stopped", "reason", cause.Error())
	return 1
}

// readStart reads the first control message, which must be start.
func readStart(r *wire.Reader) (wire.Start, error) {
	m, err := wire.ReadMessage(r, wire.ControlChannel)
	if err != nil {
		return wire.Start{}, err
	}
	s, ok := m.(wire.Start)
	if !ok {
		wire.WipeMessage(m)
		return wire.Start{}, fmt.Errorf("the first control message is %s, not start", m.Type())
	}
	return s, nil
}

// controlLoop reads control messages after start. Stop ends the run
// cleanly; anything else ends it with an error, since aviaryd and the
// netstack no longer agree on the run.
//
// start is the DNS gate's part of the start message: a set-mode to agent-mcp
// names MCP rules by id, and their hosts are those of the start rules.
func controlLoop(r *wire.Reader, dnsGate *dnsgate.Gate, start policy.Policy) error {
	for {
		m, err := wire.ReadMessage(r, wire.ControlChannel)
		if err != nil {
			if errors.Is(err, io.EOF) {
				return errors.New("the control channel closed without a stop message")
			}
			return fmt.Errorf("control channel: %w", err)
		}
		switch v := m.(type) {
		case wire.Stop:
			return errStopped
		case wire.SetMode:
			// av-netstack gives every stream to av-proxy, and the allowlist
			// is applied there and in av-injector. Only its DNS follows the
			// mode: in mode blocked it answers the agent's names alone, in mode agent-mcp also the names of its MCP
			// rules and the Mac loopback forward. The wire
			// has already validated the message.
			restrictNames(dnsGate, v.Mode, setModePolicy(start, v))
			continue
		}
		// A frame that holds a secret (injector-config, set-credential) is
		// not for av-netstack: wipe it before the run ends.
		wire.WipeMessage(m)
		return fmt.Errorf("unexpected control message %s", m.Type())
	}
}

// restrictNames sets the DNS gate for mode: in mode blocked only the names of
// the agent's rules of p are answered; in mode agent-mcp also those of its MCP
// rules and, with a forwarded port, the loopback name; in every other mode all
// names are.
func restrictNames(g *dnsgate.Gate, mode string, p policy.Policy) {
	if mode != wire.ModeBlocked && mode != wire.ModeAgentMcp {
		g.Restrict(nil)
		return
	}
	p.Mode = policy.Mode(mode)
	g.Restrict(&p)
}

// startPolicy is the part of the start message the DNS gate reads: the rules
// and the agent's rule ids.
func startPolicy(m wire.Start) policy.Policy {
	p := policy.Policy{
		Mode: policy.Mode(m.Mode), AgentRuleIDs: append([]string(nil), m.AgentRuleIDs...),
		McpRuleIDs: append([]string(nil), m.McpRuleIDs...), LoopbackPorts: append([]int(nil), m.LoopbackPorts...),
		RegistryPort: m.RegistryPort,
	}
	for _, r := range m.Policy.Rules {
		p.Rules = append(p.Rules, policy.Rule{ID: r.ID, Protocol: r.Protocol, Host: r.Host, Port: r.Port})
	}
	return p
}

// setModePolicy is the policy the DNS gate reads after a set-mode message: the
// agent's rules of the message, then the start rules for its MCP rule ids, its
// MCP rule ids and its loopback ports. An MCP id that names no start rule
// names no host here, so the gate does not answer for it (fail closed); a
// rule added during the run never reaches av-netstack.
func setModePolicy(start policy.Policy, m wire.SetMode) policy.Policy {
	p := policy.Policy{
		Mode: policy.Mode(m.Mode), McpRuleIDs: append([]string(nil), m.McpRuleIDs...),
		LoopbackPorts: append([]int(nil), m.LoopbackPorts...),
		// The registry forward comes with the start message only.
		RegistryPort: start.RegistryPort,
	}
	agent := make(map[string]bool, len(m.AgentRules))
	for _, r := range m.AgentRules {
		p.Rules = append(p.Rules, policy.Rule{ID: r.ID, Protocol: r.Protocol, Host: r.Host, Port: r.Port})
		p.AgentRuleIDs = append(p.AgentRuleIDs, r.ID)
		agent[r.ID] = true
	}
	mcp := make(map[string]bool, len(m.McpRuleIDs))
	for _, id := range m.McpRuleIDs {
		mcp[id] = true
	}
	for _, r := range start.Rules {
		if mcp[r.ID] && !agent[r.ID] {
			p.Rules = append(p.Rules, r)
		}
	}
	return p
}

// socketType returns the SO_TYPE of fd.
func socketType(fd int) (int, error) {
	kind, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil {
		return 0, fmt.Errorf("descriptor %d is not a socket: %w", fd, err)
	}
	return kind, nil
}

// vmConn takes the inherited descriptor fd, which must be a datagram socket.
func vmConn(fd int) (net.Conn, error) {
	kind, err := socketType(fd)
	if err != nil {
		return nil, err
	}
	if kind != syscall.SOCK_DGRAM {
		return nil, errors.New("the VM's socket is not a datagram socket")
	}
	return fileConn(fd, "vm-network")
}

// proxyConn takes the inherited descriptor fd, which must be a Unix stream
// socket: it carries the descriptors of the handed-off streams.
func proxyConn(fd int) (*net.UnixConn, error) {
	kind, err := socketType(fd)
	if err != nil {
		return nil, err
	}
	if kind != syscall.SOCK_STREAM {
		return nil, errors.New("the socket to av-proxy is not a stream socket")
	}
	c, err := fileConn(fd, "proxy")
	if err != nil {
		return nil, err
	}
	u, ok := c.(*net.UnixConn)
	if !ok {
		_ = c.Close()
		return nil, errors.New("the socket to av-proxy is not a Unix socket")
	}
	return u, nil
}

func fileConn(fd int, label string) (net.Conn, error) {
	file := os.NewFile(uintptr(fd), label)
	conn, err := net.FileConn(file)
	_ = file.Close()
	return conn, err
}

// channel takes an inherited stream socket or pipe for wire frames. It is
// made non-blocking first, so closing it ends a read in progress.
func channel(fd int, label string) (*os.File, error) {
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return nil, fmt.Errorf("descriptor %d is not open: %w", fd, err)
	}
	switch st.Mode & syscall.S_IFMT {
	case syscall.S_IFIFO:
	case syscall.S_IFSOCK:
		if kind, err := socketType(fd); err != nil || kind != syscall.SOCK_STREAM {
			return nil, errors.New("not a stream socket")
		}
	default:
		// A regular file or a terminal is refused, so the
		// channel is always one aviaryd holds the other end of.
		return nil, errors.New("not a pipe or a stream socket")
	}
	if err := syscall.SetNonblock(fd, true); err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), label), nil
}
