// Package inject is av-injector (10.7). It is
// the only gateway process that holds real credentials and the only one that
// dials the real network. One process serves one run.
//
// For every request av-proxy opens a stream, writes a proxy.InjectorHeader
// and the canonical request into it, and reads the answer from it. The
// injector trusts none of that: it decodes the header strictly, reads the
// request again with httpcanon, decides it again with policy.Decide and
// refuses it when its own decision differs from the header in any way. It
// puts a secret into the request only when its own decision names the slot,
// the scheme is https and the host equals the slot's host exactly. It dials
// through the address guard of netcheck, verifies the upstream certificate
// against the system roots, and streams the answer back with every secret of
// the run masked.
//
// Secrets arrive only in the injector-config control frame. They never reach
// a log line, an error text, a record or a byte written back to av-proxy.
package inject

import (
	"bytes"
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/firewall"
	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Limits. These are starting values.
const (
	// MaxUpstreamConnections bounds the requests served at once. Each
	// request uses one upstream connection, so this also bounds those. It
	// equals proxy.MaxStreams, the stream limit of av-proxy.
	MaxUpstreamConnections = 512
	// RequestHeadTimeout bounds the read of the injector header and the
	// request head from av-proxy.
	RequestHeadTimeout = 30 * time.Second
	// DialTimeout bounds name resolution and the TCP connect. It equals
	// netcheck.DialTimeout.
	DialTimeout = netcheck.DialTimeout
	// HandshakeTimeout bounds the TLS handshake with the upstream server.
	HandshakeTimeout = 10 * time.Second
	// DialAttemptTimeout bounds one connect while more addresses of the
	// host wait (as RFC 8305 does), inside DialTimeout.
	DialAttemptTimeout = 5 * time.Second
	// HandshakeAttemptTimeout bounds one TLS handshake while more addresses
	// of the host wait, inside HandshakeTimeout.
	HandshakeAttemptTimeout = 4 * time.Second
	// ResponseHeaderTimeout bounds the wait for the upstream answer's head
	// after the request is written. It is long because a model API answer
	// that does not stream sends its head only when it is complete. It
	// equals proxy.IdleTimeout.
	ResponseHeaderTimeout = 10 * time.Minute
	// IdleTimeout ends an exchange that moves no byte in either direction
	// for this long. It equals proxy.IdleTimeout.
	IdleTimeout = 10 * time.Minute
	// StopGrace bounds the wait for open exchanges to end after a stop.
	StopGrace = 5 * time.Second
	// MaxPastSecrets bounds the replaced secrets a slot keeps for the mask.
	MaxPastSecrets = 16
)

// Errors that end Run. None of them carries a byte of a frame.
var (
	ErrConfigFirst  = errors.New("inject: the first control frame is not injector-config")
	ErrStartSecond  = errors.New("inject: the second control frame is not start")
	ErrSecondConfig = errors.New("inject: a second injector-config frame")
	ErrSecondStart  = errors.New("inject: a second start frame")
	ErrControlFrame = errors.New("inject: control frame refused")
	ErrControlLost  = errors.New("inject: control channel ended")
	ErrRecordsLost  = errors.New("inject: record channel failed")
	ErrStreamsLost  = errors.New("inject: stream channel from av-proxy ended")
)

// StreamSource gives the streams av-proxy opens, one per request.
type StreamSource interface {
	// Accept returns the next stream. Any error ends the source.
	Accept() (net.Conn, error)
	Close() error
}

// DialFunc connects to an upstream host and port. g is the address guard
// built from the run's allowPrivate ranges.
type DialFunc func(ctx context.Context, g *netcheck.Guard, network, address string) (net.Conn, error)

// GuardDial is the dial of the command: the system resolver and the address
// guard of netcheck, which checks every address of the answer, dials only
// the checked addresses and checks each again just before the connect.
func GuardDial(ctx context.Context, g *netcheck.Guard, network, address string) (net.Conn, error) {
	return g.DialContext(ctx, network, address)
}

// Config is what a Server needs besides its channels.
type Config struct {
	// RunID is the run this injector serves. Every injector header must
	// name it.
	RunID string
	// Records takes the record frames.
	Records io.Writer
	// CloneLogin is name:token for the run's own clone of a private
	// repository, or nothing. It is used for the clone alone (clone.go), and
	// only when the config frame names its rules.
	CloneLogin []byte
	// Given are the values of the slots that the config frame names without one,
	// by the slot's name. The command reads them from the files of its pod; a
	// Mac has none. They are wiped once the slots have their copies.
	Given map[string][]byte
	// Line opens a connection to the Mac of the person for one call to the model. nil: the run has none.
	Line func() (net.Conn, error)
	// Sealing says that this injector may make a key that clients seal the
	// values of slots to (ADR 0022). Only the one of a keeper pod may.
	Sealing bool
	// SignIns are the ways of the agents to sign in, which a sealed value can be for.
	SignIns map[SignIn]SignInUse
	// Logger takes the injector's own log lines. It never gets a header
	// value, a body byte or a secret.
	Logger *slog.Logger
	// Now is the clock; nil means time.Now.
	Now func() time.Time
	// Dial connects upstream. The command sets GuardDial; tests replace it.
	Dial DialFunc
	// Roots verify upstream certificates. The command sets the system pool,
	// which on macOS verifies with the platform verifier; tests replace it.
	// There is no option that turns verification off.
	Roots *x509.CertPool
	// LookupNetIP and LocalAddrs go into the address guard; nil means the
	// system resolver and the Mac's interfaces. Tests replace them.
	LookupNetIP func(ctx context.Context, network, host string) ([]netip.Addr, error)
	LocalAddrs  func() ([]netip.Addr, error)
}

// state is the decision state of the run. A new one replaces it whole when
// a rule is added.
type state struct {
	pol policy.Policy
	// slotHost is the exact host each slot may go to.
	slotHost map[string]string
	// added holds the ids of the rules allow-rule added during the run; only
	// these can be removed. A state's map is never changed
	// after the state is stored.
	added map[string]bool
}

// Server is one av-injector.
type Server struct {
	cfg     Config
	log     *slog.Logger
	records *wire.Writer
	sem     chan struct{}
	ids     atomic.Uint64

	// slots, guard and fw are set once, before st is first stored, and only
	// read after that. The secret of a slot is the exception: set-credential
	// replaces it during the run, so it is read and written only under
	// secretMu.
	// dialTimeout, handshakeTimeout and the two attempt limits are the
	// constants of the same names; a test of the limits lowers them. So is
	// maskPause, which tests set so that they do not depend on the load.
	dialTimeout        time.Duration
	handshakeTimeout   time.Duration
	maskPause          time.Duration
	dialAttemptTimeout time.Duration
	handshakeAttempt   time.Duration

	slots   map[string]*slot
	asks    keyAsks
	needles [][]byte
	guard   *netcheck.Guard
	fw      *firewall.Set
	inside  *inside // nil without an exception
	// bypass is the bypass list of the start frame, set with
	// guard and fw.
	bypass []string
	st     atomic.Pointer[state]
	// secretMu guards the secret and past fields of every slot. A
	// request holds the read lock while it copies the secret into its swap
	// and its mask, so the two always see the same secret. secretGen counts
	// the swaps; it changes only under the write lock, and a mask in use
	// takes the new secrets when it sees a new count.
	secretMu  sync.RWMutex
	clone     *cloneLogin // nil without a private clone
	secretGen atomic.Uint64

	// browser holds the real values of the agent browser's sign-ins, in memory only, under its own lock.
	browser browserStore

	// nat64 holds the network's NAT64 prefixes, learned for the firewall
	// until nat64Until.
	nat64Mu    sync.Mutex
	nat64      []netip.Prefix
	nat64Until time.Time

	// loops holds the open upstream connections of the Mac loopback forward, so leaving agent-mcp can close them.
	loopMu sync.Mutex
	loops  map[*loopbackConn]struct{}

	mu      sync.Mutex
	open    map[net.Conn]struct{}
	closing bool
	wg      sync.WaitGroup

	fatalOnce sync.Once
	fatalCh   chan error
}

// New returns a Server.
func New(cfg Config) (*Server, error) {
	if cfg.Records == nil || cfg.Dial == nil || cfg.Roots == nil {
		return nil, errors.New("inject: records, dial and roots are required")
	}
	if cfg.RunID == "" {
		return nil, errors.New("inject: run id is required")
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &Server{
		cfg:                cfg,
		log:                logger,
		dialTimeout:        DialTimeout,
		handshakeTimeout:   HandshakeTimeout,
		maskPause:          maskPause,
		dialAttemptTimeout: DialAttemptTimeout,
		handshakeAttempt:   HandshakeAttemptTimeout,
		records:            wire.NewWriter(cfg.Records),
		sem:                make(chan struct{}, MaxUpstreamConnections),
		open:               make(map[net.Conn]struct{}),
		fatalCh:            make(chan error, 1),
	}, nil
}

// Run reads the control channel and serves streams until a stop frame, or
// until a channel fails. It returns nil after a stop and an error otherwise;
// the command exits non-zero on an error, and aviaryd then stops the run. Streams that arrive before the configuration is complete are
// refused.
func (s *Server) Run(control io.Reader, streams StreamSource) error {
	go s.acceptLoop(streams)
	ctrl := make(chan error, 1)
	go func() { ctrl <- s.controlLoop(wire.NewReader(control)) }()

	var err error
	select {
	case err = <-ctrl:
	case err = <-s.fatalCh:
	}
	s.beginClosing()
	_ = streams.Close()
	if s.shutdown() {
		s.wipe()
	}
	if err == nil {
		// A record write that failed while the exchanges ended still fails
		// the run: a record may be missing.
		select {
		case err = <-s.fatalCh:
		default:
		}
	}
	if err != nil {
		s.log.Error("stopped", "reason", err.Error())
	} else {
		s.log.Info("stopped")
	}
	return err
}

// controlLoop reads injector-config, then start, then allow-rule and stop.
//
// The injector-config frame carries the credentials and
// allowPrivate but no mode and no rules, and the injector must decide every
// request again. The plainest reading of the existing wire is
// taken: the injector gets the same start frame av-proxy gets, second, and
// the same allow-rule frames.
func (s *Server) controlLoop(cr *wire.Reader) error {
	values := sealed{run: s.cfg.RunID, ways: s.cfg.SignIns}
	defer values.wipe()
	m, err := s.beforeConfig(cr, &values)
	if err != nil {
		return err
	}
	cfg, ok := m.(wire.InjectorConfig)
	if !ok {
		wipeMessage(m)
		return ErrConfigFirst
	}
	if s.cfg.Given, err = values.into(cfg.Given, s.cfg.Given); err != nil {
		cfg.Wipe()
		return err
	}
	allow, err := s.configure(cfg)
	expected := cfg.BlockRanges
	cfg.Wipe()
	if err != nil {
		return err
	}

	// The run's firewall ranges come between the config and the start, in
	// order. A part out of order or out of form fails the run.
	var blocks firewall.Builder
	for {
		m, err = wire.ReadMessage(cr, wire.ControlChannel)
		if err != nil {
			return controlError(err)
		}
		br, isBlock := m.(wire.BlockRanges)
		if !isBlock {
			break
		}
		if err := blocks.Add(br); err != nil {
			s.log.Error("block-ranges refused", "reason", err.Error())
			return fmt.Errorf("%w: %w", ErrControlFrame, err)
		}
	}
	start, ok := m.(wire.Start)
	if !ok {
		wipeMessage(m)
		if _, again := m.(wire.InjectorConfig); again {
			return ErrSecondConfig
		}
		return ErrStartSecond
	}
	p, err := policyFromStart(start, allow)
	if err != nil {
		return err
	}
	fw, err := blocks.Finish(expected)
	if err != nil {
		s.log.Error("block-ranges refused", "reason", err.Error())
		return fmt.Errorf("%w: %w", ErrControlFrame, err)
	}
	s.fw = fw
	s.bypass = append([]string(nil), start.Policy.Bypass...)
	first := newState(p)
	if err := values.fits(first); err != nil {
		return err
	}
	s.st.Store(first)
	s.log.Info("started", "slots", len(s.slots), "rules", len(p.Rules))

	for {
		m, err := wire.ReadMessage(cr, wire.ControlChannel)
		if err != nil {
			return controlError(err)
		}
		switch v := m.(type) {
		case wire.AllowRule:
			if why := s.addRule(v.Rule); why != "" {
				s.forgetClone(v.Rule.ID, why)
			}
		case wire.RemoveRule:
			s.removeRule(v.ID)
		case wire.SetMode:
			if err := s.setMode(v); err != nil {
				s.log.Error("set-mode refused", "reason", err.Error())
				return fmt.Errorf("%w: set-mode: %w", ErrControlFrame, err)
			}
		case wire.SetRules:
			if err := s.setRules(v); err != nil {
				s.log.Error("set-rules refused", "reason", err.Error())
				return fmt.Errorf("%w: set-rules: %w", ErrControlFrame, err)
			}
		case wire.SetCredential:
			err := s.setCredential(v)
			v.Wipe()
			if err != nil {
				s.log.Error("set-credential refused", "slot", v.Slot, "reason", err.Error())
				return fmt.Errorf("%w: set-credential: %w", ErrControlFrame, err)
			}
			s.log.Info("credential replaced", "slot", v.Slot)
		case wire.KeyAnswer:
			s.asks.answer(v)
		case wire.SetBrowserSecret:
			// A refused browser frame changes nothing and
			// does not fail the run; a fake with no value stays a fake.
			if err := s.browser.setSecret(v); err != nil {
				s.log.Error("set-browser-secret refused", "site", v.Site, "reason", err.Error())
			}
			v.Wipe()
		case wire.BrowserCookies:
			if err := s.browser.setCookies(v); err != nil {
				s.log.Error("browser-cookies refused", "reason", err.Error())
			}
			v.Wipe()
		case wire.ClearBrowserScope:
			// A clear that cannot be taken fails the run,
			// so a sign-in the person removed is never swapped again.
			if err := s.browser.clearScope(v); err != nil {
				s.log.Error("clear-browser-scope refused", "reason", err.Error())
				return fmt.Errorf("%w: clear-browser-scope: %w", ErrControlFrame, err)
			}
			s.log.Info("browser sign-ins cleared", "scope", v.Scope, "sites", len(v.Sites))
		case wire.Stop:
			return nil
		case wire.InjectorConfig:
			v.Wipe()
			return ErrSecondConfig
		case wire.Start:
			return ErrSecondStart
		case wire.BlockRanges:
			// The firewall holds for the whole run; a part after
			// the start is refused and fails the run.
			s.log.Error("block-ranges refused", "reason", "after the start")
			return fmt.Errorf("%w: block-ranges after the start", ErrControlFrame)
		default:
			wipeMessage(m)
			return ErrControlFrame
		}
	}
}

// beforeConfig takes what a keeper sends while its run waits for sealed values,
// and returns the first other message.
func (s *Server) beforeConfig(cr *wire.Reader, values *sealed) (wire.Message, error) {
	for {
		m, err := wire.ReadMessage(cr, wire.ControlChannel)
		if err != nil {
			return nil, controlError(err)
		}
		if !s.cfg.Sealing {
			return m, nil
		}
		var answer wire.Message
		switch v := m.(type) {
		case wire.MakeSealingKey:
			answer, err = values.makeKey()
		case wire.SealedSecret:
			answer, err = values.take(v)
		default:
			return m, nil
		}
		if err != nil {
			return nil, err
		}
		s.record(answer)
	}
}

func controlError(err error) error {
	if errors.Is(err, io.EOF) {
		return ErrControlLost
	}
	// wire errors name the field and the rule, never a value.
	return fmt.Errorf("%w: %w", ErrControlFrame, err)
}

func wipeMessage(m wire.Message) { wire.WipeMessage(m) }

// setCredential replaces the secret of one slot of the injector-config frame. The new secret is copied; the caller wipes the frame's own. The
// slot's kind, header, prefix, placeholder and host stay. A request decided
// before the swap keeps the secret it copied; one after it gets the new one.
// The old secret moves to the slot's past secrets, which every answer is
// still masked for, and is wiped at the end of the run. An error means the
// frame is refused and nothing changed; its text never holds the secret.
func (s *Server) setCredential(m wire.SetCredential) error {
	sl := s.slots[m.Slot]
	if sl == nil {
		return errors.New("the injector-config frame named no such slot")
	}
	// The wire checked the length and the bytes, as for injector-config;
	// the placeholder check of a config entry needs the slot.
	if err := m.Validate(); err != nil {
		return err
	}
	if string(m.Secret.Reveal()) == sl.placeholder {
		return errors.New("secret equals the placeholder")
	}
	next := slices.Clone(m.Secret.Reveal())
	s.secretMu.Lock()
	defer s.secretMu.Unlock()
	old := sl.secret
	sl.secret = next
	// No duplicates: the current secret is not kept as a past one, and a
	// past one is kept once.
	sl.past = slices.DeleteFunc(sl.past, func(p []byte) bool {
		if bytes.Equal(p, next) {
			clear(p)
			return true
		}
		return false
	})
	if bytes.Equal(old, next) || slices.ContainsFunc(sl.past, func(p []byte) bool { return bytes.Equal(p, old) }) {
		clear(old)
	} else {
		sl.past = append(sl.past, old)
	}
	// The list holds at most MaxPastSecrets: the oldest is wiped and dropped,
	// so an answer that echoes it is no longer masked.
	for len(sl.past) > MaxPastSecrets {
		clear(sl.past[0])
		sl.past = append(sl.past[:0:0], sl.past[1:]...)
	}
	s.secretGen.Add(1)
	return nil
}

// configure takes the slots and the allowPrivate ranges of the config
// frame. The secrets are copied; the caller wipes the frame's own.
func (s *Server) configure(m wire.InjectorConfig) ([]netip.Prefix, error) {
	allow, err := netcheck.ParseAllowPrivate(m.AllowPrivate)
	if err != nil {
		return nil, fmt.Errorf("%w: allowPrivate", ErrControlFrame)
	}
	given, err := joinGiven(m.Given, s.cfg.Given)
	// The slots get copies. Nothing else keeps a value of a file.
	for _, v := range s.cfg.Given {
		clear(v)
	}
	if err != nil {
		return nil, err
	}
	onMac := map[string]bool{}
	for _, g := range m.Given {
		if g.OnMac && s.cfg.Line == nil {
			return nil, fmt.Errorf("%w: a slot is on the Mac, and there is no line", ErrControlFrame)
		}
		onMac[g.Slot] = g.OnMac
	}
	all := append(slices.Clone(m.Credentials), given...)
	defer func() {
		for _, c := range given {
			c.Secret.Wipe()
		}
	}()
	slots := make(map[string]*slot, len(all))
	needles := [][]byte{[]byte(strings.ToLower(PlaceholderPrefix))}
	for _, c := range all {
		sl := &slot{
			name: c.Slot, kind: c.Kind, header: c.Header, prefix: c.Prefix,
			placeholder: c.Placeholder, secret: slices.Clone(c.Secret.Reveal()), hosts: slices.Clone(c.Hosts), askHosts: slices.Clone(c.AskHosts),
			onMac: onMac[c.Slot],
		}
		if sl.kind == wire.CredentialBasic || sl.kind == wire.CredentialAuthorization {
			sl.header = basicHeader
		}
		slots[c.Slot] = sl
		needles = append(needles, []byte(strings.ToLower(c.Placeholder)))
	}
	if s.clone, err = newCloneLogin(m.CloneRules, s.cfg.CloneLogin); err != nil {
		return nil, err
	}
	if s.clone != nil {
		slots[cloneSlot] = s.clone.slot // so every answer is masked for it
		needles = append(needles, []byte(s.clone.slot.placeholder))
	}
	s.slots = slots
	s.needles = needles
	s.guard = &netcheck.Guard{
		AllowPrivate: allow,
		LookupNetIP:  s.cfg.LookupNetIP,
		LocalAddrs:   s.cfg.LocalAddrs,
	}
	s.inside = s.newInside(m)
	return allow, nil
}

// policyFromStart builds the policy. Its allowPrivate must equal the one of
// the config frame, so the policy and the address guard never disagree.
func policyFromStart(m wire.Start, allow []netip.Prefix) (policy.Policy, error) {
	p := policy.Policy{Mode: policy.Mode(m.Mode)}
	for _, r := range m.Policy.Rules {
		p.Rules = append(p.Rules, ruleFromWire(r))
	}
	p.Deny = append([]string(nil), m.Policy.Deny...)
	p.AgentRuleIDs = append([]string(nil), m.AgentRuleIDs...)
	p.McpRuleIDs = append([]string(nil), m.McpRuleIDs...)
	p.LoopbackPorts = append([]int(nil), m.LoopbackPorts...)
	p.RegistryPort = m.RegistryPort
	fromStart, err := netcheck.ParseAllowPrivate(m.Policy.AllowPrivate)
	if err != nil || !slices.Equal(fromStart, allow) {
		return policy.Policy{}, fmt.Errorf("%w: policy.allowPrivate differs from the injector config", ErrControlFrame)
	}
	p.AllowPrivate = allow
	return p, nil
}

func ruleFromWire(r wire.Rule) policy.Rule {
	limit := r.MaxRequestBytes
	return policy.Rule{
		ID: r.ID, Name: r.Name, Protocol: r.Protocol, Host: r.Host, Port: r.Port,
		Methods: append([]string(nil), r.Methods...), Paths: append([]string(nil), r.Paths...),
		Credential: r.Credential, MaxRequestBytes: &limit, WebSocket: r.WebSocket, Schema: r.Schema,
		ModelGateway: policy.GatewayOf(policy.ModelGateway(r.ModelGateway)),
	}
}

// newState computes the slot hosts of p.
//
// A credential slot carries no host on the wire. The host of
// a slot is the host of the rules that name it, and it counts only when
// every such rule names the same exact name: no wildcard and no address. Otherwise the slot has no host and its secret
// is never sent.
func newState(p policy.Policy) *state {
	hosts := map[string]string{}
	bad := map[string]bool{}
	for _, r := range p.Rules {
		if r.Credential == "" {
			continue
		}
		h, addr, err := policy.CanonicalHost(r.Host)
		if err != nil || addr.IsValid() {
			bad[r.Credential] = true
			continue
		}
		if prev, ok := hosts[r.Credential]; ok && prev != h {
			bad[r.Credential] = true
		}
		hosts[r.Credential] = h
	}
	for name := range bad {
		delete(hosts, name)
	}
	return &state{pol: p, slotHost: hosts}
}

// addRule adds a rule to the live policy, as av-proxy does: a
// rule with the id of an existing one is refused.
//
// The slot hosts are fixed by the start frame. An allow-rule
// never carries a credential, so one that names a slot, or that would
// replace a rule that names one, is refused and is an alert. The run goes
// on with the rules it had.
func (s *Server) addRule(r wire.Rule) (refused string) {
	old := s.st.Load()
	slotName := r.Credential
	for _, have := range old.pol.Rules {
		if have.ID == r.ID && have.Credential != "" && slotName == "" {
			slotName = have.Credential
		}
	}
	if slotName != "" {
		s.refuseRule(old, r, slotName)
		return "it names or replaces a credential rule"
	}
	// No Allow while the mode is blocked, nor in agent-mcp, as in av-proxy.
	if old.pol.Mode == policy.ModeBlocked || old.pol.Mode == policy.ModeAgentMcp {
		refused = "the network mode is " + string(old.pol.Mode)
		s.log.Error("allow-rule refused", "reason", refused, "rule", r.ID)
		return refused
	}
	// A rule never replaces one, as in av-proxy.
	for _, have := range old.pol.Rules {
		if have.ID == r.ID {
			s.log.Error("allow-rule refused", "reason", "the id is in use", "rule", r.ID)
			return "the id is in use"
		}
	}
	if len(old.pol.Rules) >= wire.MaxRules {
		s.log.Error("allow-rule refused", "reason", "rule list is full", "rule", r.ID)
		return "the rule list is full"
	}
	// A limit for a bypass host could never hold, as at the
	// start (wire.BypassConflict); av-proxy refuses the same rule.
	if why := wire.BypassConflict(r, s.bypass); why != "" {
		s.log.Error("allow-rule refused", "reason", why, "rule", r.ID)
		return why
	}
	next := old.pol
	next.Rules = make([]policy.Rule, 0, len(old.pol.Rules)+1)
	next.Rules = append(next.Rules, old.pol.Rules...)
	next.Rules = append(next.Rules, ruleFromWire(r))
	added := make(map[string]bool, len(old.added)+1)
	for k := range old.added {
		added[k] = true
	}
	added[r.ID] = true
	s.st.Store(&state{pol: next, slotHost: old.slotHost, added: added})
	s.log.Info("rule added", "rule", r.ID)
	return ""
}

// setMode switches the mode for the next request. In one swap it sets the mode and puts the agent's rules for that mode
// in the place of those the policy has, as at a start in that mode. The slot
// hosts are those of the start frame and never change: a replacement that
// names another credential or host is refused, so the secret still goes only
// where the start frame put it. Rules added during the run and the other
// start rules stay. A request already decided goes on. An error means the
// message is bad and the state is unchanged.
func (s *Server) setMode(m wire.SetMode) error {
	old := s.st.Load()
	repl := make([]policy.Rule, 0, len(m.AgentRules))
	for _, r := range m.AgentRules {
		// The agent's rules meet the bypass list as at the
		// start.
		if why := wire.BypassConflict(r, s.bypass); why != "" {
			return errors.New(why)
		}
		repl = append(repl, ruleFromWire(r))
	}
	rules, err := policy.ReplaceRules(old.pol.Rules, repl, old.added)
	if err != nil {
		return err
	}
	// An MCP rule id must name a rule of the policy, as in
	// av-proxy; otherwise the switch is refused.
	if id := policy.MissingRuleID(rules, m.McpRuleIDs); id != "" {
		return fmt.Errorf("mcp rule %s is not in the policy", id)
	}
	// The registry cache is never a loopback-forward port.
	if old.pol.RegistryPort != 0 && slices.Contains(m.LoopbackPorts, old.pol.RegistryPort) {
		return fmt.Errorf("loopback port %d is the registry port", old.pol.RegistryPort)
	}
	want := policy.Policy{McpRuleIDs: m.McpRuleIDs, LoopbackPorts: m.LoopbackPorts}
	if string(old.pol.Mode) == m.Mode && (m.Mode != wire.ModeAgentMcp || policy.SameMcp(old.pol, want)) {
		s.log.Info("set-mode: no change", "mode", m.Mode)
		return nil
	}
	next := old.pol
	next.Mode = policy.Mode(m.Mode)
	next.Rules = rules
	next.AgentRuleIDs = make([]string, 0, len(m.AgentRules))
	for _, r := range m.AgentRules {
		next.AgentRuleIDs = append(next.AgentRuleIDs, r.ID)
	}
	// Leaving agent-mcp drops its hosts and forwards (the wire refuses both
	// fields in any other mode).
	next.McpRuleIDs = append([]string(nil), m.McpRuleIDs...)
	next.LoopbackPorts = append([]int(nil), m.LoopbackPorts...)
	s.st.Store(&state{pol: next, slotHost: old.slotHost, added: old.added})
	s.log.Info("mode changed", "mode", m.Mode)
	if old.pol.Mode == policy.ModeAgentMcp {
		s.closeLoopbacks(next)
	}
	return nil
}

// setRules puts the rules of a pod's live run in the place of the old ones, in one swap, and answers. The slot hosts are
// those of the start: a rule can take a credential away or give it back, and never send it to another host.
func (s *Server) setRules(m wire.SetRules) error {
	old := s.st.Load()
	if old.pol.Mode != policy.ModeAllowlist && old.pol.Mode != policy.ModeBlocked {
		return errors.New("the network mode is " + string(old.pol.Mode))
	}
	next := old.pol
	next.Mode, next.AgentRuleIDs = policy.Mode(m.Mode), nil
	next.Rules = make([]policy.Rule, 0, len(m.Rules))
	for _, r := range m.Rules {
		if why := wire.BypassConflict(r, s.bypass); why != "" {
			return errors.New(why)
		}
		if r.Credential != "" {
			host, addr, err := policy.CanonicalHost(r.Host)
			if err != nil || addr.IsValid() || old.slotHost[r.Credential] != host {
				return fmt.Errorf("the rule %s sends a credential to another host", r.ID)
			}
		}
		next.Rules = append(next.Rules, ruleFromWire(r))
	}
	next.Deny = append([]string(nil), m.Deny...)
	s.st.Store(&state{pol: next, slotHost: old.slotHost})
	s.log.Info("rules changed", "mode", m.Mode, "rules", len(m.Rules))
	s.record(wire.RulesSet{Number: m.Number})
	return nil
}

// removeRule takes a rule that allow-rule added out of the live policy, as
// av-proxy does. It refuses, logs and keeps the state for an
// unknown id, a rule of the start frame and a rule that names a credential.
func (s *Server) removeRule(id string) {
	old := s.st.Load()
	at := -1
	for i, have := range old.pol.Rules {
		if have.ID == id {
			at = i
		}
	}
	switch {
	case at < 0:
		s.log.Error("remove-rule refused", "reason", "unknown id", "rule", id)
		return
	case !old.added[id]:
		s.log.Error("remove-rule refused", "reason", "the rule is not one added during the run", "rule", id)
		return
	case old.pol.Rules[at].Credential != "":
		s.log.Error("remove-rule refused", "reason", "the rule names a credential", "rule", id)
		return
	}
	next := old.pol
	next.Rules = make([]policy.Rule, 0, len(old.pol.Rules)-1)
	next.Rules = append(next.Rules, old.pol.Rules[:at]...)
	next.Rules = append(next.Rules, old.pol.Rules[at+1:]...)
	added := make(map[string]bool, len(old.added))
	for k := range old.added {
		if k != id {
			added[k] = true
		}
	}
	s.st.Store(&state{pol: next, slotHost: old.slotHost, added: added})
	s.forgetClone(id, "")
	s.log.Info("rule removed", "rule", id)
}

// refuseRule logs and records a refused allow-rule. The alert names the
// slot's own host when it has one, else the rule's host; it carries no
// value of the rule beyond the host and the slot name.
func (s *Server) refuseRule(st *state, r wire.Rule, slotName string) {
	s.log.Error("allow-rule refused", "reason", "an allow-rule may not name or replace a credential rule",
		"rule", r.ID, "slot", slotName)
	host := st.slotHost[slotName]
	if host == "" {
		host = r.Host
	}
	a := wire.Alert{Ts: s.micros(), Kind: wire.AlertPlaceholderMisuse, Host: host, Slot: slotName, Detail: detailAllowRule}
	if a.Validate() != nil {
		a.Slot = ""
		if a.Validate() != nil {
			s.log.Error("alert not recordable", "kind", a.Kind, "rule", r.ID)
			return
		}
	}
	s.record(a)
}

func (s *Server) fatal(err error) {
	s.fatalOnce.Do(func() { s.fatalCh <- err })
}

func (s *Server) acceptLoop(streams StreamSource) {
	for {
		c, err := streams.Accept()
		if err != nil {
			s.mu.Lock()
			closing := s.closing
			s.mu.Unlock()
			if !closing {
				s.fatal(ErrStreamsLost)
			}
			return
		}
		select {
		case s.sem <- struct{}{}:
		default:
			s.log.Error("stream refused", "reason", ReasonBusy)
			_ = c.Close()
			continue
		}
		if !s.track(c) {
			<-s.sem
			_ = c.Close()
			continue
		}
		go func() {
			defer s.wg.Done()
			defer func() { <-s.sem }()
			defer func() {
				_ = c.Close()
				s.untrack(c)
			}()
			s.serve(c)
		}()
	}
}

// track registers a stream from av-proxy so shutdown can close it and wait
// for its exchange. It refuses once shutdown has begun. The wait group is
// counted under the same lock, so shutdown never waits on a group that may
// still grow.
func (s *Server) track(c net.Conn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closing {
		return false
	}
	s.open[c] = struct{}{}
	s.wg.Add(1)
	return true
}

// trackUpstream registers an upstream connection so shutdown can close it.
// Its exchange is already counted.
func (s *Server) trackUpstream(c net.Conn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closing {
		return false
	}
	s.open[c] = struct{}{}
	return true
}

// beginClosing marks the start of shutdown, before the stream source is
// closed, so the accept loop does not take the close for a lost channel.
func (s *Server) beginClosing() {
	s.asks.close()
	s.mu.Lock()
	s.closing = true
	s.mu.Unlock()
}

func (s *Server) untrack(c net.Conn) {
	s.mu.Lock()
	delete(s.open, c)
	s.mu.Unlock()
}

// shutdown closes every open connection and waits for the exchanges. It
// reports whether they all ended in time.
func (s *Server) shutdown() bool {
	s.mu.Lock()
	s.closing = true
	for c := range s.open {
		_ = c.Close()
	}
	s.mu.Unlock()
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
		return true
	case <-time.After(StopGrace):
		s.log.Error("exchanges did not end in time")
		return false
	}
}

// wipe overwrites every secret. It runs only when no exchange can read one.
// Before the state is stored the control loop may still be filling the
// slots, so nothing is wiped then; the process ends anyway.
func (s *Server) wipe() {
	if s.st.Load() == nil {
		return
	}
	s.secretMu.Lock()
	defer s.secretMu.Unlock()
	for _, sl := range s.slots {
		clear(sl.secret)
		for _, p := range sl.past {
			clear(p)
		}
	}
	s.browser.wipe()
}

func (s *Server) micros() int64 { return s.cfg.Now().UnixMicro() }

// record writes one record. A record that fails its own check is a fault of
// the injector and is logged; a write that fails ends the run, since a
// record may be missing.
func (s *Server) record(m wire.Message) {
	payload, err := wire.Encode(m)
	if err != nil {
		s.log.Error("record refused by its own check", "type", string(m.Type()), "reason", err.Error())
		return
	}
	if err := s.records.WriteFrame(payload); err != nil {
		s.fatal(ErrRecordsLost)
	}
}
