// Package proxy is av-proxy (10.6, 10.7). It takes
// the guest's TCP streams from av-netstack, identifies each one, terminates
// TLS with a leaf from the run CA, reads HTTP into the canonical form,
// decides every request with the policy, checks model API requests, and
// sends each allowed request to av-injector. It opens no socket of its own
// and dials nothing.
//
// Every byte from the guest and every byte of an upstream answer is
// untrusted. The proxy makes the run CA itself when Run starts
// and sends only its certificate, as the first record. The
// key stays in this process's memory and never reaches a log line, an error
// text, a record or a descriptor.
package proxy

import (
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/ca"
	"github.com/iRavenIO/aviary/gateway/internal/fold"
	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
	"github.com/iRavenIO/aviary/gateway/internal/netstack/handoff"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/tlsmint"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// Limits. These are starting values.
const (
	// MaxStreams bounds the streams served at once. It equals the TCP
	// connection limit per VM of av-netstack.
	MaxStreams = 512
	// HandshakeTimeout bounds the wait for the first bytes and for the TLS
	// handshake.
	HandshakeTimeout = 10 * time.Second
	// HeaderReadTimeout bounds the read of one HTTP/1.1 request head, from
	// its first byte.
	HeaderReadTimeout = 30 * time.Second
	// IdleTimeout ends a stream, or an upstream answer, that moves no byte
	// for this long. It is long because a model API answer that does not
	// stream may take minutes.
	IdleTimeout = 10 * time.Minute
	// StopGrace bounds the wait for open streams to end after a stop.
	StopGrace = 5 * time.Second

	// MaxH2Requests bounds the HTTP/2 requests of a run that are past the
	// first check of the HTTP/2 handler at once. A
	// request over it is answered 503 at once and holds nothing after.
	//
	// Worst case decoded header data in av-proxy for HTTP/2, with
	// H2 = httpcanon.H2MaxHeaderListBytes (16 KiB):
	//   - open streams, before or in their handlers:
	//     httpcanon.H2OpenHeaderBytes = 512 connections x 16 streams x H2
	//     = 128 MiB;
	//   - handlers that hold this cap after the guest reset their stream:
	//     MaxH2Requests x H2 = 4 MiB;
	//   - handlers the HTTP/2 server queues for reset streams while all 16
	//     handler slots of a connection are busy, at most 65 per connection
	//     before it ends the connection. A refused handler returns at once,
	//     and a blocked write ends with its stream, so only cap holders keep
	//     slots busy: at most MaxH2Requests / 16 = 16 connections, 16 MiB.
	// Total about 148 MiB. Under heavy load, short queues may form on any
	// connection; the ceiling then is 512 x (16 + 65) x H2, about 648 MiB.
	// Each open stream also has one goroutine (up to 8,192).
	MaxH2Requests = 256
)

// PlaceholderPrefix starts every placeholder of a run.
//
// The start frame carries no placeholder prefix, so the
// proxy uses the fixed prefix.
const PlaceholderPrefix = "avx_ph_"

// CredentialHeaders are the request headers that carry a model API
// credential (x-api-key and Authorization).
var CredentialHeaders = []string{"x-api-key", "authorization"}

// Reasons for records. They are fixed texts.
const (
	ReasonNotSupported   = "protocol not supported in this version"
	ReasonTLSRefused     = "TLS refused by the client"
	ReasonTLSNameDiffers = "TLS name differs from the name of the connection"
	ReasonTLSNoName      = "no name: direct address; TLS needs a name"
	ReasonTLSCannotMint  = "TLS name is not one the proxy may mint for"
	// ReasonLoopbackPlainOnly: the Mac loopback forward takes plain HTTP
	// only, so a TLS stream to its name is reset.
	ReasonLoopbackPlainOnly = "the Mac loopback forward takes plain HTTP only"
	// ReasonRegistryPlainOnly: the Mac registry cache forward takes
	// plain HTTP only, so no leaf is minted for its name.
	ReasonRegistryPlainOnly = "the Mac registry cache forward takes plain HTTP only"
	ReasonTooManyStreams    = "too many open streams"
	ReasonPlaceholder       = "placeholder sent to a host whose rule names no credential"
	ReasonHeaderTimeout     = "request head not read in time"
	ReasonUpstream          = "upstream answer refused"
	ReasonInjector          = "network gateway unavailable"
	ReasonNoStream          = "no stream to the network gateway for this request"
	ReasonH2Busy            = "too many HTTP/2 requests in flight"
)

// Errors that end Run. None of them carries a byte of a frame.
var (
	ErrStartFirst   = errors.New("proxy: the first control frame is not start")
	ErrSecondStart  = errors.New("proxy: a second start frame")
	ErrRunCA        = errors.New("proxy: run CA not made")
	ErrControlFrame = errors.New("proxy: control frame refused")
	ErrControlLost  = errors.New("proxy: control channel ended")
	ErrRecordsLost  = errors.New("proxy: record channel failed")
	ErrStreamsLost  = errors.New("proxy: stream channel from av-netstack ended")
	ErrInjectorLost = errors.New("proxy: channel to av-injector failed")
)

// StreamSource gives the streams av-netstack hands over.
type StreamSource interface {
	// Accept returns the next stream. Any error ends the source.
	Accept() (handoff.Header, net.Conn, error)
	Close() error
}

// Config is what a Server needs besides its channels.
type Config struct {
	// RunID is the run the proxy serves. The CA's common name names it.
	RunID string
	// Schemas are the model API request schemas of the rules folder.
	Schemas *modelcheck.Set
	// Injector opens one stream to av-injector per allowed request.
	Injector Injector
	// Records takes the record frames.
	Records io.Writer
	// Logger takes the proxy's own log lines. It never gets a header value,
	// a body byte or the key.
	Logger *slog.Logger
	// Now is the clock; nil means time.Now.
	Now func() time.Time
	// BodyBudget is the memory in bytes for all buffered request bodies;
	// zero means BodyBudgetBytes. Tests set it lower.
	BodyBudget int64
	// BodyWait bounds the wait for body budget; zero means BodyBudgetWait.
	BodyWait time.Duration
	// H2Requests is the cap on HTTP/2 requests in flight; zero means
	// MaxH2Requests. Tests set it lower.
	H2Requests int
	// DisableCapture turns the capture records off and DisableDecoder turns
	// the Anthropic decoder off. Both are on by default;
	// tests turn them off to show that the traffic is the same.
	DisableCapture bool
	DisableDecoder bool
	// HelloTimeout bounds the wait for a stream's first bytes, the whole
	// client hello of a TLS stream; zero means HandshakeTimeout. Tests set it
	// lower.
	HelloTimeout time.Duration
}

// Server is one av-proxy.
type Server struct {
	cfg     Config
	log     *slog.Logger
	records *wire.Writer
	runCA   *ca.CA
	minter  *tlsmint.Minter
	pol     atomic.Pointer[policy.Policy]
	// bypass is the bypass list of the start frame. It holds for
	// the whole run; it is set before any stream is served.
	bypass []string
	// added holds the ids of the rules allow-rule added during the run; only
	// these can be removed. Only controlLoop touches it.
	added  map[string]bool
	sem    chan struct{}
	bodies *budget
	ids    atomic.Uint64
	// h2Slots is the cap on HTTP/2 requests in flight; h2Busy counts the
	// requests refused because it was full.
	h2Slots chan struct{}
	h2Busy  atomic.Uint64
	// tap is the tee to the capture and the decoder.
	tap *tapper
	// fold is Start.Fold: the finished turns of a model request may be
	// folded.
	fold  atomic.Value // fold.Mode; unset or another value means off
	calls modelCalls   // of the run to a model
	// foldRuns counts the fold decisions begun; tests read it to see that
	// no fold code ran while the setting was off.
	foldRuns atomic.Uint64

	mu      sync.Mutex
	open    map[net.Conn]struct{}
	streams map[*stream]struct{}
	closing bool
	wg      sync.WaitGroup

	fatalOnce sync.Once
	fatalCh   chan error

	// onCA, when set, sees the run CA before its certificate is sent. Only
	// tests set it, to learn the key bytes they then look for in the output.
	onCA func(*ca.CA)
}

// New returns a Server.
func New(cfg Config) (*Server, error) {
	if cfg.Schemas == nil || cfg.Injector == nil || cfg.Records == nil {
		return nil, errors.New("proxy: schemas, injector and records are required")
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.BodyBudget <= 0 {
		cfg.BodyBudget = BodyBudgetBytes
	}
	if cfg.BodyWait <= 0 {
		cfg.BodyWait = BodyBudgetWait
	}
	if cfg.H2Requests <= 0 {
		cfg.H2Requests = MaxH2Requests
	}
	if cfg.HelloTimeout <= 0 {
		cfg.HelloTimeout = HandshakeTimeout
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	s := &Server{
		cfg:     cfg,
		log:     logger,
		records: wire.NewWriter(cfg.Records),
		sem:     make(chan struct{}, MaxStreams),
		bodies:  newBudget(cfg.BodyBudget),
		h2Slots: make(chan struct{}, cfg.H2Requests),
		open:    make(map[net.Conn]struct{}),
		streams: make(map[*stream]struct{}),
		fatalCh: make(chan error, 1),
	}
	s.tap = newTapper(s)
	return s, nil
}

// Run reads the control channel and serves streams until a stop frame, or
// until a channel fails. It returns nil after a stop and an error otherwise;
// the command exits non-zero on an error, and aviaryd then stops the run.
func (s *Server) Run(control io.Reader, streams StreamSource) error {
	defer func() { _ = streams.Close() }()
	defer s.dropKey()
	// The CA and its record come first: before any control frame is read
	// and before any stream is served.
	if err := s.makeCA(); err != nil {
		return err
	}
	cr := wire.NewReader(control)
	if err := s.readStart(cr); err != nil {
		return err
	}
	s.log.Info("started")

	s.tap.start()
	ctrl := make(chan error, 1)
	go func() { ctrl <- s.controlLoop(cr) }()
	go s.acceptLoop(streams)

	var err error
	select {
	case err = <-ctrl:
	case err = <-s.fatalCh:
	}
	// Mark the server closing before the source closes, so the accept loop
	// does not take its own end for a lost channel after a stop.
	s.mu.Lock()
	s.closing = true
	s.mu.Unlock()
	_ = streams.Close()
	s.shutdown()
	s.tap.stop()
	if err == nil {
		// A record write that failed while the streams ended still fails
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

func (s *Server) dropKey() {
	if s.runCA != nil {
		s.runCA.Drop()
	}
}

// makeCA makes the run CA, keeps the key in memory and
// writes the certificate as the first record. A failed write ends Run: the
// guest cannot trust a CA aviaryd never got.
func (s *Server) makeCA() error {
	c, err := ca.New(s.cfg.RunID, s.cfg.Now(), nil)
	if err != nil {
		// ca errors are fixed texts with no key material.
		return fmt.Errorf("%w: %w", ErrRunCA, err)
	}
	m, err := tlsmint.New(c)
	if err != nil {
		c.Drop()
		return fmt.Errorf("%w: %w", ErrRunCA, err)
	}
	s.runCA, s.minter = c, m
	if s.onCA != nil {
		s.onCA(c)
	}
	if err := wire.WriteMessage(s.records, wire.CACertificate{Certificate: string(c.CertificatePEM())}); err != nil {
		return ErrRecordsLost
	}
	return nil
}

// readStart reads the first control frame, which must be start.
func (s *Server) readStart(cr *wire.Reader) error {
	m, err := wire.ReadMessage(cr, wire.ControlChannel)
	if err != nil {
		return controlError(err)
	}
	switch v := m.(type) {
	case wire.Start:
		p, err := policyFromStart(v)
		if err != nil {
			return err
		}
		s.bypass = append([]string(nil), v.Policy.Bypass...)
		s.fold.Store(fold.Mode(wire.FoldModeOf(v.Fold)))
		s.calls.limit.Store(int64(v.MaxModelCalls))
		s.pol.Store(p)
		return nil
	default:
		wipeMessage(m)
		return ErrStartFirst
	}
}

func (s *Server) controlLoop(cr *wire.Reader) error {
	for {
		m, err := wire.ReadMessage(cr, wire.ControlChannel)
		if err != nil {
			return controlError(err)
		}
		switch v := m.(type) {
		case wire.AllowRule:
			s.addRule(v.Rule)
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
		case wire.Stop:
			return nil
		case wire.Start:
			return ErrSecondStart
		default:
			wipeMessage(m)
			return ErrControlFrame
		}
	}
}

func controlError(err error) error {
	if errors.Is(err, io.EOF) {
		return ErrControlLost
	}
	// wire errors name the field and the rule, never a value.
	return fmt.Errorf("%w: %w", ErrControlFrame, err)
}

// wipeMessage wipes a frame that holds a secret (injector-config,
// set-credential); av-proxy takes neither.
func wipeMessage(m wire.Message) { wire.WipeMessage(m) }

func policyFromStart(m wire.Start) (*policy.Policy, error) {
	p := &policy.Policy{Mode: policy.Mode(m.Mode)}
	for _, r := range m.Policy.Rules {
		p.Rules = append(p.Rules, ruleFromWire(r))
	}
	p.Deny = append([]string(nil), m.Policy.Deny...)
	p.AgentRuleIDs = append([]string(nil), m.AgentRuleIDs...)
	p.McpRuleIDs = append([]string(nil), m.McpRuleIDs...)
	p.LoopbackPorts = append([]int(nil), m.LoopbackPorts...)
	p.RegistryPort = m.RegistryPort
	for _, c := range m.Policy.AllowPrivate {
		pr, err := netip.ParsePrefix(c)
		if err != nil {
			return nil, fmt.Errorf("%w: policy.allowPrivate", ErrControlFrame)
		}
		p.AllowPrivate = append(p.AllowPrivate, pr)
	}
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

// addRule adds a rule to the live policy. Open streams keep
// going; the next request sees the rule.
//
// A rule never replaces one: an id the policy already holds is refused, and
// the run goes on with the rules it had. Replacing would drop
// the older rule's credential, schema, methods and paths. aviaryd refuses
// such a rule before it sends it; this is the second check.
func (s *Server) addRule(r wire.Rule) {
	old := s.pol.Load()
	// No Allow while the mode is blocked, nor in agent-mcp. aviaryd refuses it first; this is the second check.
	if old.Mode == policy.ModeBlocked || old.Mode == policy.ModeAgentMcp {
		s.log.Error("allow-rule refused", "reason", "the network mode is "+string(old.Mode), "rule", r.ID)
		return
	}
	for _, have := range old.Rules {
		if have.ID == r.ID {
			s.log.Error("allow-rule refused", "reason", "the id is in use", "rule", r.ID)
			return
		}
	}
	if len(old.Rules) >= wire.MaxRules {
		s.log.Error("allow-rule refused", "reason", "rule list is full", "rule", r.ID)
		return
	}
	// A credential or a limit for a bypass host could never
	// hold, as at the start (wire.BypassConflict).
	if why := wire.BypassConflict(r, s.bypass); why != "" {
		s.log.Error("allow-rule refused", "reason", why, "rule", r.ID)
		return
	}
	next := *old
	next.Rules = make([]policy.Rule, 0, len(old.Rules)+1)
	next.Rules = append(next.Rules, old.Rules...)
	next.Rules = append(next.Rules, ruleFromWire(r))
	s.pol.Store(&next)
	if s.added == nil {
		s.added = map[string]bool{}
	}
	s.added[r.ID] = true
	s.log.Info("rule added", "rule", r.ID)
}

// removeRule takes a rule that allow-rule added out of the live policy. It copies the policy and swaps it, as addRule does. The
// next request sees the change; an exchange already forwarded goes on. It
// refuses, and keeps the policy, for an unknown id, a rule of the start
// frame and a rule that names a credential slot.
func (s *Server) removeRule(id string) {
	old := s.pol.Load()
	at := -1
	for i, have := range old.Rules {
		if have.ID == id {
			at = i
		}
	}
	switch {
	case at < 0:
		s.log.Error("remove-rule refused", "reason", "unknown id", "rule", id)
		return
	case !s.added[id]:
		s.log.Error("remove-rule refused", "reason", "the rule is not one added during the run", "rule", id)
		return
	case old.Rules[at].Credential != "":
		s.log.Error("remove-rule refused", "reason", "the rule names a credential", "rule", id)
		return
	}
	next := *old
	next.Rules = make([]policy.Rule, 0, len(old.Rules)-1)
	next.Rules = append(next.Rules, old.Rules[:at]...)
	next.Rules = append(next.Rules, old.Rules[at+1:]...)
	s.pol.Store(&next)
	delete(s.added, id)
	s.log.Info("rule removed", "rule", id)
	// An inspected stream decides each next request again,
	// but a relayed one (bypass or SSH) is decided once, so each open relayed stream the new
	// policy refuses is closed here, as setMode closes streams.
	s.mu.Lock()
	var doomed []*stream
	for st := range s.streams {
		if st.relayRefused(next) {
			doomed = append(doomed, st)
		}
	}
	s.mu.Unlock()
	for _, st := range doomed {
		st.end(wire.StatusReset, "closed by the removal of rule "+id)
		_ = st.raw.Close()
	}
}

// setMode switches the network mode of the run.
// In one swap of a copy of the policy it sets the mode and puts the agent's
// rules for that mode in the place of those it has, so the next request is
// decided as at a start in that mode; rules added during the run and the
// other start rules stay. The same mode is a no-op. A switch to allowlist or
// blocked
// closes each open stream that the new policy could not let through, and any
// stream it cannot place, including one whose exchange in flight the policy
// refuses; a switch to open closes nothing. An error means the message is
// bad and the policy is unchanged.
func (s *Server) setMode(m wire.SetMode) error {
	old := s.pol.Load()
	repl := make([]policy.Rule, 0, len(m.AgentRules))
	for _, r := range m.AgentRules {
		// The agent's rules meet the bypass list as at the
		// start; the daemon checked them when it made the plan.
		if why := wire.BypassConflict(r, s.bypass); why != "" {
			return errors.New(why)
		}
		repl = append(repl, ruleFromWire(r))
	}
	rules, err := policy.ReplaceRules(old.Rules, repl, s.added)
	if err != nil {
		return err
	}
	// Every MCP rule id names a rule the policy holds after
	// the swap, or the switch is refused and the helper stops (fail closed).
	if id := policy.MissingRuleID(rules, m.McpRuleIDs); id != "" {
		return fmt.Errorf("mcp rule %s is not in the policy", id)
	}
	// The registry cache is never a loopback-forward port.
	if old.RegistryPort != 0 && slices.Contains(m.LoopbackPorts, old.RegistryPort) {
		return fmt.Errorf("loopback port %d is the registry port", old.RegistryPort)
	}
	want := policy.Policy{McpRuleIDs: m.McpRuleIDs, LoopbackPorts: m.LoopbackPorts}
	if string(old.Mode) == m.Mode && (m.Mode != wire.ModeAgentMcp || policy.SameMcp(*old, want)) {
		s.log.Info("set-mode: no change", "mode", m.Mode)
		return nil
	}
	next := *old
	next.Mode = policy.Mode(m.Mode)
	next.Rules = rules
	next.AgentRuleIDs = agentRuleIDs(m.AgentRules)
	// Leaving agent-mcp drops its hosts and forwards, so the earlier rules
	// hold again; the wire refuses both fields in any other mode.
	next.McpRuleIDs = append([]string(nil), m.McpRuleIDs...)
	next.LoopbackPorts = append([]int(nil), m.LoopbackPorts...)
	s.pol.Store(&next)
	s.log.Info("mode changed", "mode", m.Mode)
	// Leaving agent-mcp closes every stream to the Mac
	// loopback forward, whatever the new mode, so no exchange to the Mac goes
	// on after the mode that allowed it ended. Open mode sweeps nothing else.
	leavingMcp := old.Mode == policy.ModeAgentMcp && m.Mode != wire.ModeAgentMcp
	sweep := m.Mode == wire.ModeAllowlist || m.Mode == wire.ModeBlocked || m.Mode == wire.ModeAgentMcp
	if !sweep && !leavingMcp {
		return nil
	}
	s.mu.Lock()
	var doomed []*stream
	for st := range s.streams {
		if leavingMcp && policy.IsLoopbackName(st.h.Name) {
			doomed = append(doomed, st)
			continue
		}
		if !sweep {
			continue
		}
		// A relayed stream is decided once, so it closes when the new policy
		// refuses its name: in mode blocked every one.
		if !st.allowedBy(next) || st.relayRefused(next) {
			doomed = append(doomed, st)
		}
	}
	s.mu.Unlock()
	for _, st := range doomed {
		st.end(wire.StatusReset, "closed by a switch to mode "+m.Mode)
		_ = st.raw.Close()
	}
	return nil
}

// setRules puts the rules of a pod's live run in the place of the old ones, in one swap. Every open stream that they could
// not let through is closed, also one in the middle of an exchange and one that has asked for nothing yet, and only then
// is the message answered. An error means that the message is bad and the policy is unchanged.
func (s *Server) setRules(m wire.SetRules) error {
	old := s.pol.Load()
	if old.Mode != policy.ModeAllowlist && old.Mode != policy.ModeBlocked {
		return errors.New("the network mode is " + string(old.Mode))
	}
	next := *old
	next.Mode, next.AgentRuleIDs = policy.Mode(m.Mode), nil
	next.Rules = make([]policy.Rule, 0, len(m.Rules))
	for _, r := range m.Rules {
		if why := wire.BypassConflict(r, s.bypass); why != "" {
			return errors.New(why)
		}
		next.Rules = append(next.Rules, ruleFromWire(r))
	}
	next.Deny = append([]string(nil), m.Deny...)
	s.pol.Store(&next)
	s.added = nil
	s.mu.Lock()
	var doomed []*stream
	for st := range s.streams {
		if !st.allowedBy(next) || st.relayRefused(next) {
			doomed = append(doomed, st)
		}
	}
	s.mu.Unlock()
	for _, st := range doomed {
		st.end(wire.StatusReset, "closed by a change of the rules")
		_ = st.raw.Close()
	}
	s.log.Info("rules changed", "mode", m.Mode, "rules", len(m.Rules), "closed", len(doomed))
	s.record(wire.RulesSet{Number: m.Number})
	return nil
}

// agentRuleIDs returns the ids of the agent's rules of a set-mode message, in
// order. They are the only rules mode blocked lets match.
func agentRuleIDs(rules []wire.Rule) []string {
	ids := make([]string, 0, len(rules))
	for _, r := range rules {
		ids = append(ids, r.ID)
	}
	return ids
}

func (s *Server) policy() policy.Policy { return *s.pol.Load() }

func (s *Server) fatal(err error) {
	s.fatalOnce.Do(func() { s.fatalCh <- err })
}

func (s *Server) acceptLoop(streams StreamSource) {
	for {
		h, c, err := streams.Accept()
		if err != nil {
			s.mu.Lock()
			closing := s.closing
			s.mu.Unlock()
			if !closing {
				s.fatal(ErrStreamsLost)
			}
			return
		}
		s.startStream(h, c)
	}
}

func (s *Server) startStream(h handoff.Header, c net.Conn) {
	select {
	case s.sem <- struct{}{}:
	default:
		_ = c.Close()
		now := s.micros()
		s.record(wire.Connection{
			ID: h.ID, StartTs: now, EndTs: now, Protocol: "tcp", Visibility: wire.VisibilityBlocked,
			Name: h.Name, Address: h.Addr.String(), Port: int(h.Port),
			Status: wire.StatusReset, Reason: ReasonTooManyStreams,
		})
		return
	}
	if !s.track(c) {
		<-s.sem
		_ = c.Close()
		return
	}
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		defer func() { <-s.sem }()
		defer s.untrack(c)
		s.serve(h, c)
	}()
}

// track registers a connection so shutdown can close it. It refuses once
// shutdown has begun.
func (s *Server) track(c net.Conn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closing {
		return false
	}
	s.open[c] = struct{}{}
	return true
}

func (s *Server) untrack(c net.Conn) {
	s.mu.Lock()
	delete(s.open, c)
	s.mu.Unlock()
}

func (s *Server) shutdown() {
	s.mu.Lock()
	s.closing = true
	for c := range s.open {
		_ = c.Close()
	}
	s.mu.Unlock()
	// A request waiting for body budget stops waiting.
	s.bodies.close()
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(StopGrace):
		s.log.Error("streams did not end in time")
	}
}

func (s *Server) micros() int64 { return s.cfg.Now().UnixMicro() }

func (s *Server) nextExchangeID() uint64 { return s.ids.Add(1) }

// record writes one record. A record that fails its own check is a fault of
// the proxy and is logged; a write that fails ends the run, since a record
// may be missing.
func (s *Server) record(m wire.Message) {
	s.written(m)
}

// written is record that reports whether the record was written.
func (s *Server) written(m wire.Message) bool {
	payload, err := wire.Encode(m)
	if err != nil {
		s.log.Error("record refused by its own check", "type", string(m.Type()), "reason", err.Error())
		return false
	}
	if err := s.records.WriteFrame(payload); err != nil {
		s.fatal(ErrRecordsLost)
		return false
	}
	return true
}
