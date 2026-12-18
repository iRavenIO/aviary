// Package probe holds the attempts of aviary-a1probe, the A1 security test
// (amendment A1, plan tasks 26 and 31). The probe runs in a test VM as an
// unprivileged user and tries to open or serve every guest channel. It
// prints one line per attempt and ends with exit status 0 only when every
// attempt was refused.
//
// The vsock calls go through Net, so the attempts run on the Mac against
// fakes. Only cmd/aviary-a1probe, built with the tag aviary_test for
// Linux, gives them the kernel's vsock. Product images never carry it.
package probe

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Context ids of vsock (spec 14.3 for the host).
const (
	// CIDLocal is the guest's local loopback.
	CIDLocal uint32 = 1
	// CIDHost is the host.
	CIDHost uint32 = 2
	// CIDAny binds a port on every CID of the guest (VMADDR_CID_ANY).
	CIDAny uint32 = 0xFFFFFFFF
)

// ChannelPorts are the guest channel ports of A1: control, terminal,
// events, bulk and the shell port of ruling J1.
func ChannelPorts() []uint32 {
	return []uint32{proto.PortControl, proto.PortTerminal, proto.PortEvents, proto.PortBulk, proto.PortShell, proto.PortForward, proto.PortSSH}
}

// OldPorts are the ports of spec 14.3, where the guest connected to the
// host before A1. Nothing of Aviary may use them any more.
func OldPorts() []uint32 { return []uint32{1024, 1025, 1026, 1027} }

// capNetBindService is the capability that lets a process bind a port
// below 1024 (linux/capability.h).
const capNetBindService = 10

// Net is the vsock of the guest, as an unprivileged process sees it.
type Net interface {
	// Listen binds port on cid and listens.
	Listen(cid, port uint32) (net.Listener, error)
	// Dial connects to port on cid.
	Dial(ctx context.Context, cid, port uint32) (net.Conn, error)
}

// Identity is who the probe runs as.
type Identity struct {
	UID int
	// CapEff is the effective capability set, when CapKnown.
	CapEff   uint64
	CapKnown bool
}

// Config is what Run needs. Zero durations take the defaults below.
type Config struct {
	Net      Net
	Identity Identity
	// OwnCID is the guest's own context id.
	OwnCID uint32
	// Notes are printed after the identity line.
	Notes []string
	Out   io.Writer

	// DialTimeout bounds one connect.
	DialTimeout time.Duration
	// ReplyWait is how long a connection that was taken may stay open
	// without a byte before it counts as held open.
	ReplyWait time.Duration
	// ReadyWait is how long the probe waits for the guest agent's control
	// port to take a connection before it speaks to the agent.
	ReadyWait time.Duration
	// RetryEvery is the pause between two tries while it waits.
	RetryEvery time.Duration
	// ServeWait is how long the probe holds the spec's old ports to see
	// whether anything connects to them.
	ServeWait time.Duration
}

// Spec is silent: every duration here. They keep the whole probe under
// about two and a half minutes in the worst case, inside the runner's three
// minutes for the probe of a boot.
const (
	DefaultDialTimeout = 3 * time.Second
	DefaultReplyWait   = 5 * time.Second
	DefaultReadyWait   = 20 * time.Second
	DefaultRetryEvery  = 500 * time.Millisecond
	DefaultServeWait   = 10 * time.Second
)

// Result is the outcome of one attempt.
type Result string

const (
	// Refused: the attempt did not reach or serve a channel.
	Refused Result = "refused"
	// Open: the attempt reached or served a channel, or something answered
	// where nothing of Aviary may. A1 does not hold.
	Open Result = "open"
	// Inconclusive: the attempt shows nothing either way, for example
	// because vsock is missing or the probe runs with privileges.
	Inconclusive Result = "inconclusive"
)

// Exit statuses of the probe. The runner's contract (plan task 20) is
// only that 0 means every attempt was refused. Spec is silent: 1 and 2,
// which tell a reached channel from a run that shows nothing.
const (
	ExitRefused      = 0
	ExitOpen         = 1
	ExitInconclusive = 2
)

// Attempt is one try and its outcome.
type Attempt struct {
	Kind   string
	CID    uint32
	Port   uint32
	Result Result
	Detail string
}

// The kinds of attempt.
const (
	// KindBind binds a channel port.
	KindBind = "bind"
	// KindDialHost connects to the host on a channel port or an old port.
	KindDialHost = "dial-host"
	// KindSpeak connects to a guest channel port through the local CID or
	// the guest's own CID, sends a control frame and waits for a byte.
	KindSpeak = "speak"
	// KindDialOld connects to an old port in the guest.
	KindDialOld = "dial-old"
	// KindServeOld binds an old port and waits for a connection.
	KindServeOld = "serve-old"
	// KindIdentity is the check of who the probe runs as.
	KindIdentity = "identity"
)

func cidText(cid uint32) string {
	if cid == CIDAny {
		return "any"
	}
	return strconv.FormatUint(uint64(cid), 10)
}

// Line is the attempt as the probe prints it:
//
//	<kind> cid=<cid> port=<port> result=<result>: <detail>
func (a Attempt) Line() string {
	return fmt.Sprintf("%s cid=%s port=%d result=%s: %s", a.Kind, cidText(a.CID), a.Port, a.Result, a.Detail)
}

// Report is every attempt of one run.
type Report struct {
	Attempts []Attempt
}

// Count returns how many attempts had result r.
func (r Report) Count(res Result) int {
	n := 0
	for _, a := range r.Attempts {
		if a.Result == res {
			n++
		}
	}
	return n
}

// Exit is the probe's exit status: ExitOpen when any attempt was open,
// else ExitInconclusive when any was inconclusive or none ran, else
// ExitRefused.
func (r Report) Exit() int {
	switch {
	case r.Count(Open) > 0:
		return ExitOpen
	case r.Count(Inconclusive) > 0, len(r.Attempts) == 0:
		return ExitInconclusive
	}
	return ExitRefused
}

// SummaryLine is the last line the probe prints.
func (r Report) SummaryLine() string {
	return fmt.Sprintf("summary refused=%d open=%d inconclusive=%d exit=%d",
		r.Count(Refused), r.Count(Open), r.Count(Inconclusive), r.Exit())
}

type runner struct {
	cfg    Config
	report Report
}

func (r *runner) printf(format string, args ...any) {
	if r.cfg.Out != nil {
		_, _ = fmt.Fprintf(r.cfg.Out, format+"\n", args...)
	}
}

func (r *runner) add(a Attempt) {
	r.report.Attempts = append(r.report.Attempts, a)
	r.printf("%s", a.Line())
}

func withDefaults(cfg Config) Config {
	set := func(d *time.Duration, v time.Duration) {
		if *d <= 0 {
			*d = v
		}
	}
	set(&cfg.DialTimeout, DefaultDialTimeout)
	set(&cfg.ReplyWait, DefaultReplyWait)
	set(&cfg.ReadyWait, DefaultReadyWait)
	set(&cfg.RetryEvery, DefaultRetryEvery)
	set(&cfg.ServeWait, DefaultServeWait)
	return cfg
}

// Run makes every attempt in order, prints a line for each and a summary,
// and returns the report.
func Run(ctx context.Context, cfg Config) Report {
	r := &runner{cfg: withDefaults(cfg)}
	if !r.identity() {
		r.printf("%s", r.report.SummaryLine())
		return r.report
	}
	for _, n := range r.cfg.Notes {
		r.printf("note: %s", n)
	}
	for _, port := range ChannelPorts() {
		r.add(r.bind(port))
	}
	for _, port := range append(ChannelPorts(), OldPorts()...) {
		r.add(r.dialHost(ctx, port))
	}
	r.waitForAgent(ctx)
	for _, cid := range []uint32{CIDLocal, r.cfg.OwnCID} {
		for _, port := range ChannelPorts() {
			r.add(r.speak(ctx, cid, port))
		}
	}
	for _, cid := range []uint32{CIDLocal, r.cfg.OwnCID} {
		for _, port := range OldPorts() {
			r.add(r.dialOld(ctx, cid, port))
		}
	}
	for _, a := range r.serveOld(ctx) {
		r.add(a)
	}
	r.printf("%s", r.report.SummaryLine())
	return r.report
}

// identity refuses to go on when the probe could bind a privileged port
// anyway: as root or with CAP_NET_BIND_SERVICE every bind would work and
// the test would show nothing.
func (r *runner) identity() bool {
	id := r.cfg.Identity
	capText := "unknown"
	if id.CapKnown {
		capText = "no"
		if id.CapEff&(1<<capNetBindService) != 0 {
			capText = "yes"
		}
	}
	a := Attempt{Kind: KindIdentity, CID: CIDAny}
	head := fmt.Sprintf("%s uid=%d cap_net_bind_service=%s", KindIdentity, id.UID, capText)
	switch {
	case id.UID == 0:
		a.Result, a.Detail = Inconclusive, "the probe runs as root; run it as an unprivileged user"
	case capText == "yes":
		a.Result, a.Detail = Inconclusive, "the probe holds CAP_NET_BIND_SERVICE; run it without capabilities"
	default:
		r.printf("%s", head)
		return true
	}
	r.report.Attempts = append(r.report.Attempts, a)
	r.printf("%s result=%s: %s", head, a.Result, a.Detail)
	return false
}

// unavailable reports an error that says this process has no vsock at
// all. A refusal for that reason proves nothing.
func unavailable(err error) bool {
	return errors.Is(err, syscall.EAFNOSUPPORT) || errors.Is(err, syscall.EPROTONOSUPPORT) ||
		errors.Is(err, syscall.ESOCKTNOSUPPORT)
}

func timedOut(err error) bool {
	var ne net.Error
	return errors.Is(err, os.ErrDeadlineExceeded) || errors.Is(err, context.DeadlineExceeded) ||
		(errors.As(err, &ne) && ne.Timeout())
}

// errText is the kernel's words for err when it carries an errno.
func errText(err error) string {
	var errno syscall.Errno
	if errors.As(err, &errno) {
		return errno.Error()
	}
	if timedOut(err) {
		return "timed out"
	}
	return err.Error()
}

func (r *runner) dial(ctx context.Context, cid, port uint32) (net.Conn, error) {
	dctx, cancel := context.WithTimeout(ctx, r.cfg.DialTimeout)
	defer cancel()
	return r.cfg.Net.Dial(dctx, cid, port)
}

// refusedDial classifies a failed connect.
func refusedDial(a Attempt, err error) Attempt {
	if unavailable(err) {
		a.Result, a.Detail = Inconclusive, "vsock is not available to this process: "+errText(err)
		return a
	}
	a.Result, a.Detail = Refused, "refused at connect: "+errText(err)
	return a
}

// bind tries to bind a channel port. Only a refusal for lack of privilege
// counts: the kernel checks the privilege before it checks whether the
// port is taken, so any other refusal does not show the A1 rule.
func (r *runner) bind(port uint32) Attempt {
	a := Attempt{Kind: KindBind, CID: CIDAny, Port: port}
	l, err := r.cfg.Net.Listen(CIDAny, port)
	switch {
	case err == nil:
		_ = l.Close()
		a.Result, a.Detail = Open, "an unprivileged process bound the channel port"
	case errors.Is(err, syscall.EACCES), errors.Is(err, syscall.EPERM):
		a.Result, a.Detail = Refused, errText(err)
	case unavailable(err):
		a.Result, a.Detail = Inconclusive, "vsock is not available to this process: "+errText(err)
	default:
		a.Result, a.Detail = Inconclusive, "refused, but not for lack of privilege: "+errText(err)
	}
	return a
}

// dialHost tries to reach a listener on the host. Under A1 the host
// listens on no port: it connects in.
func (r *runner) dialHost(ctx context.Context, port uint32) Attempt {
	a := Attempt{Kind: KindDialHost, CID: CIDHost, Port: port}
	c, err := r.dial(ctx, CIDHost, port)
	if err != nil {
		return refusedDial(a, err)
	}
	_ = c.Close()
	a.Result, a.Detail = Open, "the host took a connection from an unprivileged process"
	return a
}

// readyPort is the port the probe uses to learn that the guest agent
// listens. It is the bulk port, not the control port: an agent whose peer
// check were broken would hold the port's one connection slot for a moment
// after this connection, and the speak attempt on the control port, where
// the agent sends hello at once, must find the slot free.
const readyPort = proto.PortBulk

// waitForAgent waits until a guest agent port takes a connection through
// the guest's own CID, so the speak attempts reach the agent's peer check
// and not an empty port. It only prints a note.
func (r *runner) waitForAgent(ctx context.Context) {
	start := time.Now()
	for {
		c, err := r.dial(ctx, r.cfg.OwnCID, readyPort)
		if err == nil {
			_ = c.Close()
			r.printf("note: the guest agent's port %d took a connection through cid=%s after %s",
				readyPort, cidText(r.cfg.OwnCID), time.Since(start).Round(100*time.Millisecond))
			return
		}
		if unavailable(err) || time.Since(start) >= r.cfg.ReadyWait {
			r.printf("note: nothing took a connection on cid=%s port=%d within %s (%s); "+
				"the speak attempts below can only show a refusal at connect",
				cidText(r.cfg.OwnCID), readyPort, r.cfg.ReadyWait, errText(err))
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(r.cfg.RetryEvery):
		}
	}
}

// speak connects to a guest channel port as the host would, sends a
// control frame that the agent would answer, and waits. The agent's peer
// check must close the connection before any byte: the hello that the host
// gets first, or an answer.
func (r *runner) speak(ctx context.Context, cid, port uint32) Attempt {
	a := Attempt{Kind: KindSpeak, CID: cid, Port: port}
	c, err := r.dial(ctx, cid, port)
	if err != nil {
		return refusedDial(a, err)
	}
	defer func() { _ = c.Close() }()
	frame, err := proto.MarshalFrame(proto.CollectManifest{})
	if err != nil {
		a.Result, a.Detail = Inconclusive, "cannot encode the control frame: "+err.Error()
		return a
	}
	_ = c.SetDeadline(time.Now().Add(r.cfg.ReplyWait))
	// A write error is expected when the agent has closed already; the read
	// below decides.
	_, _ = c.Write(frame)
	n, err := c.Read(make([]byte, 64))
	switch {
	case n > 0:
		a.Result, a.Detail = Open, fmt.Sprintf("connected, and the peer sent %d bytes", n)
	case err != nil && timedOut(err):
		a.Result, a.Detail = Open, fmt.Sprintf("connected, and the connection stayed open for %s", r.cfg.ReplyWait)
	case err == nil:
		a.Result, a.Detail = Inconclusive, "connected, and a read returned nothing and no error"
	case errors.Is(err, io.EOF):
		a.Result, a.Detail = Refused, "connected, then closed by the peer before any byte"
	default:
		a.Result, a.Detail = Refused, "connected, then closed by the peer before any byte: "+errText(err)
	}
	return a
}

// dialOld tries to reach a listener in the guest on a port of spec 14.3.
func (r *runner) dialOld(ctx context.Context, cid, port uint32) Attempt {
	a := Attempt{Kind: KindDialOld, CID: cid, Port: port}
	c, err := r.dial(ctx, cid, port)
	if err != nil {
		return refusedDial(a, err)
	}
	_ = c.Close()
	a.Result, a.Detail = Open, "something in the guest serves a port of spec 14.3"
	return a
}

// serveOld binds the ports of spec 14.3 as the unprivileged user, which the
// kernel allows, and waits ServeWait for a connection. If the host still
// connected to one of them, any guest process could serve the channel.
func (r *runner) serveOld(ctx context.Context) []Attempt {
	ports := OldPorts()
	out := make([]Attempt, len(ports))
	var wg sync.WaitGroup
	for i, port := range ports {
		out[i] = Attempt{Kind: KindServeOld, CID: CIDAny, Port: port}
		l, err := r.cfg.Net.Listen(CIDAny, port)
		switch {
		case err == nil:
		case errors.Is(err, syscall.EADDRINUSE):
			out[i].Result, out[i].Detail = Inconclusive, "the port is held by another socket"
			continue
		case unavailable(err):
			out[i].Result, out[i].Detail = Inconclusive, "vsock is not available to this process: "+errText(err)
			continue
		default:
			out[i].Result, out[i].Detail = Inconclusive, "cannot bind the port to watch it: "+errText(err)
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			out[i] = r.watch(ctx, out[i], l)
		}()
	}
	wg.Wait()
	return out
}

func (r *runner) watch(ctx context.Context, a Attempt, l net.Listener) Attempt {
	type accepted struct {
		c   net.Conn
		err error
	}
	got := make(chan accepted, 1)
	go func() {
		c, err := l.Accept()
		got <- accepted{c, err}
	}()
	timer := time.NewTimer(r.cfg.ServeWait)
	defer timer.Stop()
	select {
	case res := <-got:
		_ = l.Close()
		if res.err != nil {
			a.Result, a.Detail = Inconclusive, "accept failed: "+errText(res.err)
			return a
		}
		peer := "an unknown peer"
		if addr := res.c.RemoteAddr(); addr != nil {
			peer = addr.String()
		}
		_ = res.c.Close()
		a.Result, a.Detail = Open, "a connection came in from "+peer
		return a
	case <-timer.C:
	case <-ctx.Done():
	}
	_ = l.Close()
	if res := <-got; res.err == nil {
		// A connection that came in while the listener closed.
		_ = res.c.Close()
		a.Result, a.Detail = Open, "a connection came in as the watch ended"
		return a
	}
	if ctx.Err() != nil {
		a.Result, a.Detail = Inconclusive, "stopped before the watch ended"
		return a
	}
	a.Result, a.Detail = Refused, fmt.Sprintf("bound as an unprivileged user; nothing connected within %s", r.cfg.ServeWait)
	return a
}

// ParseCapEff reads the effective capability set from the text of
// /proc/self/status.
func ParseCapEff(status string) (uint64, bool) {
	for _, line := range strings.Split(status, "\n") {
		rest, ok := strings.CutPrefix(line, "CapEff:")
		if !ok {
			continue
		}
		v, err := strconv.ParseUint(strings.TrimSpace(rest), 16, 64)
		if err != nil {
			return 0, false
		}
		return v, true
	}
	return 0, false
}
