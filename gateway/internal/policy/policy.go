// Package policy is the network policy engine.
//
// Decide is a pure function: it reads only its arguments, does no I/O, reads
// no clock and keeps no state. av-proxy runs it on every request and
// av-injector runs it again before it connects.
//
// What this package does not do: it does not know the Mac's own addresses
// and does not resolve names. The injector checks the real address just
// before it connects (fixed blocks). Decide checks only an
// address the request names directly.
package policy

import (
	"fmt"
	"net/netip"
	"slices"
	"strings"
)

// Mode is run.network.mode.
type Mode string

// The modes.
const (
	ModeAllowlist Mode = "allowlist"
	ModeOpen      Mode = "open"
	// ModeBlocked is the allowlist cut down to the agent's own
	// rules: only a rule whose id is in Policy.AgentRuleIDs may match. User
	// and project rules, rules added during the run and the bypass list do
	// not hold while it is in force; they stay in the policy, so leaving it
	// restores them.
	ModeBlocked Mode = "blocked"
	// ModeAgentMcp is ModeBlocked plus the rules whose id is
	// in Policy.McpRuleIDs (the hosts of the run's MCP servers) and the Mac
	// loopback forwards of Policy.LoopbackPorts, nothing else.
	ModeAgentMcp Mode = "agent-mcp"
)

// ValidMode reports whether m is one of the modes this package decides with.
func ValidMode(m Mode) bool {
	return m == ModeAllowlist || m == ModeOpen || m == ModeBlocked || m == ModeAgentMcp
}

// LoopbackName is the one VM-side name of the Mac loopback forward. A plain http request to LoopbackName:<port> goes to 127.0.0.1:<port>
// on the Mac, only in ModeAgentMcp and only for a port in
// Policy.LoopbackPorts. No rule ever matches the name, in any mode, so only
// that path can allow it. The .internal top-level name is reserved for
// private use, so no public name can collide with it.
const LoopbackName = "mac.aviary.internal"

// MaxLoopbackPorts bounds Policy.LoopbackPorts. The same bound
// as the count of MCP servers of a configuration.
const MaxLoopbackPorts = 32

// LoopbackRuleID is the rule id a decision for the loopback forward on port
// carries, so the record names the forward like a rule.
func LoopbackRuleID(port int) string { return fmt.Sprintf("%s%d", LoopbackRulePrefix, port) }

// LoopbackRulePrefix starts every LoopbackRuleID. It is reserved: a rule of
// the config or of the agent with an id that starts with it is refused, so no
// rule can pass for the loopback forward in a record or a decision.
const LoopbackRulePrefix = "mac-loopback-"

// MinLoopbackPort is the lowest Mac loopback port the forward may reach. The
// gateway cannot check that a listed port belongs to an MCP server, so it
// refuses the system ports below 1024 instead: no MCP server needs one, and
// they hold the Mac's own services.
const MinLoopbackPort = 1024

// MissingRuleID returns the first id of ids that names no rule of rules, or
// "" when every id names one.
func MissingRuleID(rules []Rule, ids []string) string {
	have := make(map[string]bool, len(rules))
	for _, r := range rules {
		have[r.ID] = true
	}
	for _, id := range ids {
		if !have[id] {
			return id
		}
	}
	return ""
}

// SameMcp reports whether a and b carry the same MCP rule ids and loopback
// ports.
func SameMcp(a, b Policy) bool {
	return slices.Equal(a.McpRuleIDs, b.McpRuleIDs) && slices.Equal(a.LoopbackPorts, b.LoopbackPorts)
}

// IsLoopbackName reports whether the canonical form of rawHost is LoopbackName.
func IsLoopbackName(rawHost string) bool {
	host, _, err := CanonicalHost(rawHost)
	return err == nil && host == LoopbackName
}

// RegistryName is the VM-side name of the Mac registry cache, av-registry. A plain http GET or HEAD to RegistryName on port RegistryVMPort
// goes to 127.0.0.1:Policy.RegistryPort on the Mac, and only while the run's
// policy allows RegistryUpstreamHost for the same request: the cache fetches
// from the Mac, so a run must not reach through it a registry its own policy
// refuses. No rule ever matches the name, in any mode, and a rule that names
// it is refused (Validate), so only that path can allow it.
const RegistryName = "registry.aviary.internal"

// RegistryVMPort is the one port of RegistryName. Plain
// HTTP on the default port, as the image's mirror setting names it.
const RegistryVMPort = 80

// RegistryUpstreamHost is the registry the cache fetches from. The forward is
// open only when the policy allows this host for the request.
const RegistryUpstreamHost = "registry-1.docker.io"

// RegistryTokenHost is the one host the cache fetches anonymous tokens from.
const RegistryTokenHost = "auth.docker.io"

// RegistryBlobHosts are the only hosts the cache follows a blob redirect to.
// A real pull from a VM used production.cloudfront.docker.com. The other
// is the Cloudflare host of Docker Hub. A host Docker Hub adds later is
// refused until it is listed here.
var RegistryBlobHosts = []string{"production.cloudflare.docker.com", "production.cloudfront.docker.com"}

// RegistryHosts returns every host the cache may contact. The forward is
// open only when the run's policy allows each of them.
func RegistryHosts() []string {
	return append([]string{RegistryUpstreamHost, RegistryTokenHost}, RegistryBlobHosts...)
}

// RegistryRuleID is the rule id a decision for the registry forward carries.
// It is reserved like LoopbackRulePrefix: a rule whose id starts with it is
// refused.
const RegistryRuleID = "mac-registry"

// IsRegistryName reports whether the canonical form of rawHost is RegistryName.
func IsRegistryName(rawHost string) bool {
	host, _, err := CanonicalHost(rawHost)
	return err == nil && host == RegistryName
}

// IsReservedRuleID reports whether a rule of the config or the agent may not
// carry id: the ids of the Mac loopback forward and of the registry forward.
func IsReservedRuleID(id string) bool {
	return strings.HasPrefix(id, LoopbackRulePrefix) || strings.HasPrefix(id, RegistryRuleID)
}

// NamesReservedHost reports whether the host pattern of a rule names
// RegistryName, exactly or by a wildcard. Such a rule is refused, so no rule
// can pass for the registry forward. A pattern that cannot be read is false:
// Validate reports it on its own.
func NamesReservedHost(pattern string) bool {
	hp, err := parseHostPattern(pattern)
	return err == nil && hp.matchRule(RegistryName)
}

// Rule protocols.
const (
	ProtocolHTTP = "http"
	ProtocolTCP  = "tcp"
)

// DefaultMaxRequestBytes is the body limit of a rule that sets none
// ("1 MiB unless the rule says otherwise").
const DefaultMaxRequestBytes int64 = 1 << 20

// NoLimit in Decision.MaxRequestBytes means the request has no body limit:
// open mode with no matching rule.
const NoLimit int64 = -1

// UnknownBodyBytes in Request.BodyBytes means the size is not known yet
// (a chunked or streamed body). The caller then enforces
// Decision.MaxRequestBytes while it streams.
const UnknownBodyBytes int64 = -1

// What a rule with no methods allows. The stricter reading
// is taken: only the read methods GET and HEAD. A rule that must allow a
// write lists its methods.
func isDefaultMethod(m string) bool { return m == "GET" || m == "HEAD" }

// Rule is one network rule, with the fields of
// schemas/rule.schema.json and AviaryKit's Rule. Only enabled rules in scope
// are passed in; the configuration fold has already applied
// run.network.disable and an Allow during the run.
type Rule struct {
	ID   string
	Name string
	// Protocol is "http" (the default when empty) or "tcp". tcp rules are
	// deferred in v1 and never match.
	Protocol string
	// Host is an exact name, or *.example.com for every subdomain of
	// example.com but not example.com itself.
	Host string
	// Port is the rule's port, 0 when absent.
	// An absent port means the default port of the
	// request's scheme (80 for http, 443 for https), not any port.
	// A rule that names a credential matches https only, so for it an absent port means 443.
	Port int
	// Methods in capitals. Empty means GET and HEAD (see defaultMethods).
	Methods []string
	// Paths are path patterns. Empty means every path.
	Paths []string
	// Credential is a credential slot, or empty.
	Credential string
	// MaxRequestBytes is the body limit; nil means DefaultMaxRequestBytes.
	MaxRequestBytes *int64
	// WebSocket allows a WebSocket upgrade in allowlist mode.
	WebSocket bool
	// Schema is a request schema the body must match, or empty.
	Schema string
	// ModelGateway says that Host is a model gateway in the place of a provider, or nil.
	ModelGateway *ModelGateway
}

// ModelGateway is a server that takes the calls of a provider's API and holds the keys and the ceilings of cost.
type ModelGateway struct {
	// For is the provider's host, and Base stands before its paths.
	For, Base string
	// Run is the run that the calls count for, and Ceiling what it may cost, in the unit of the gateway. 0 is none.
	Run     string
	Ceiling int64
}

// GatewayOf gives a copy of g, or nil when it is empty.
func GatewayOf(g ModelGateway) *ModelGateway {
	if g == (ModelGateway{}) {
		return nil
	}
	return &g
}

// Call gives the host and the path that the provider itself would have got.
func (g *ModelGateway) Call(host, path string) (string, string) {
	if g == nil {
		return host, path
	}
	rest, ok := strings.CutPrefix(path, g.Base)
	if !ok || !strings.HasPrefix(rest, "/") {
		return host, path
	}
	return g.For, rest
}

// Policy is everything Decide needs besides the request.
type Policy struct {
	Mode  Mode
	Rules []Rule
	// Deny is run.network.deny: host patterns blocked in both modes.
	Deny []string
	// AllowPrivate is run.network.allowPrivate. Each entry must lie inside
	// 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 or fc00::/7, as the address
	// guard of gateway/internal/netcheck requires. An entry outside them
	// blocks every request, as the guard refuses every address. An entry
	// opens only the plain form of an address, never an IPv4 address carried
	// inside an IPv6 one.
	AllowPrivate []netip.Prefix
	// AgentRuleIDs are the ids of the run's agent rules. Only
	// ModeBlocked reads them; in the other modes they change nothing. It is
	// never written after the policy is made, so copies may share it.
	AgentRuleIDs []string
	// McpRuleIDs are the ids of the rules for the hosts of the run's MCP
	// servers. Only ModeAgentMcp reads them. Never written
	// after the policy is made.
	McpRuleIDs []string
	// LoopbackPorts are the Mac loopback ports the forward may reach. Only
	// ModeAgentMcp reads them. Never written after the policy is made.
	LoopbackPorts []int
	// RegistryPort is the Mac loopback port of av-registry, or 0 when the
	// registry forward is off. It comes with the start message and
	// holds in every mode; a mode change keeps it.
	RegistryPort int
}

// loopbackPortListed reports whether p forwards port to the Mac loopback.
func (p Policy) loopbackPortListed(port int) bool {
	if p.Mode != ModeAgentMcp {
		return false
	}
	for _, lp := range p.LoopbackPorts {
		if lp == port {
			return true
		}
	}
	return false
}

// Effective returns the policy Decide applies. For ModeBlocked it is the
// allowlist with only the rules whose id is in AgentRuleIDs; for ModeAgentMcp
// the rules whose id is in AgentRuleIDs or McpRuleIDs. Any other policy is
// returned as it is. A blocked policy with no agent rule ids allows nothing,
// so a missing list fails closed. The loopback forward is not a rule: Decide
// reads it from the policy before Effective.
func (p Policy) Effective() Policy {
	if p.Mode != ModeBlocked && p.Mode != ModeAgentMcp {
		return p
	}
	ids := make(map[string]bool, len(p.AgentRuleIDs)+len(p.McpRuleIDs))
	for _, id := range p.AgentRuleIDs {
		ids[id] = true
	}
	if p.Mode == ModeAgentMcp {
		for _, id := range p.McpRuleIDs {
			ids[id] = true
		}
	}
	out := p
	out.Mode = ModeAllowlist
	out.Rules = make([]Rule, 0, len(ids))
	for _, r := range p.Rules {
		if ids[r.ID] {
			out.Rules = append(out.Rules, r)
		}
	}
	return out
}

// Request is the request as the proxy read it after strict validation.
type Request struct {
	// Scheme is "http" or "https".
	Scheme string
	// Host is the name or address the request is for, without the port.
	// An IPv6 address may be written in brackets.
	Host string
	// Port is the destination port.
	Port int
	// Method is the request method, in capitals.
	Method string
	// Path is the request target in origin form: a path and an optional
	// query. It is canonicalized and checked here.
	Path string
	// BodyBytes is the body size, or UnknownBodyBytes.
	BodyBytes int64
	// WebSocket is true for a WebSocket upgrade.
	WebSocket bool
}

// Reason says why a request was allowed or blocked. The values are stable
// and may be written to records.
type Reason string

// Every reason Decide gives.
const (
	ReasonRuleMatched     Reason = "rule matched"
	ReasonOpenMode        Reason = "open mode"
	ReasonInvalidMode     Reason = "invalid network mode"
	ReasonInvalidDeny     Reason = "invalid always-blocked entry"
	ReasonInvalidPrivate  Reason = "invalid allowPrivate entry"
	ReasonBadScheme       Reason = "scheme not supported"
	ReasonBadPort         Reason = "invalid port"
	ReasonBadMethod       Reason = "invalid method"
	ReasonConnect         Reason = "CONNECT is not allowed"
	ReasonBadHost         Reason = "invalid host"
	ReasonBlockedName     Reason = "always-blocked name"
	ReasonDenied          Reason = "always-blocked by run.network.deny"
	ReasonBlockedAddress  Reason = "blocked address"
	ReasonDirectAddress   Reason = "no name: direct address"
	ReasonBadPath         Reason = "invalid path"
	ReasonNoRule          Reason = "no rule matches"
	ReasonBodyTooLarge    Reason = "body over the rule's limit"
	ReasonWebSocketDenied Reason = "WebSocket not allowed by the rule"
	ReasonOutsideRule     Reason = "request outside the rule for this host"
	ReasonCleartext       Reason = "credential rule needs https"
	ReasonLoopback        Reason = "Mac loopback forward"
	ReasonLoopbackDenied  Reason = "Mac loopback forward not allowed"
	ReasonRegistry        Reason = "Mac registry cache"
	ReasonRegistryDenied  Reason = "Mac registry cache not allowed"
)

// Decision is the result of Decide.
type Decision struct {
	Allowed bool
	Reason  Reason
	// Detail adds facts for the record, such as the host or the range.
	Detail string
	// RuleID is the id of the matching rule, or empty.
	RuleID string
	// Credential and Schema come from the matching rule.
	Credential   string
	Schema       string
	ModelGateway *ModelGateway
	// MaxRequestBytes is the body limit to enforce while streaming, or
	// NoLimit.
	MaxRequestBytes int64
	// Host and Path are the canonical forms the decision was made on, when
	// they could be read.
	Host string
	Path string
}

func block(r Reason, detail string) Decision {
	return Decision{Reason: r, Detail: detail}
}

// isMethodToken is the method form of schemas/rule.schema.json: capitals only.
func isMethodToken(m string) bool {
	if m == "" {
		return false
	}
	for i := 0; i < len(m); i++ {
		if m[i] < 'A' || m[i] > 'Z' {
			return false
		}
	}
	return true
}

// Decide returns whether the request may go out. It fails closed: anything
// it cannot read is blocked.
func Decide(p Policy, req Request) Decision {
	if !ValidMode(p.Mode) {
		return block(ReasonInvalidMode, string(p.Mode))
	}
	mode := p.Mode
	forward := p
	p = p.Effective()
	deny := make([]hostPattern, 0, len(p.Deny))
	for _, d := range p.Deny {
		hp, err := parseHostPattern(d)
		if err != nil {
			// An always-blocked entry that cannot be read
			// blocks everything, so a typo never opens what it meant to close.
			return block(ReasonInvalidDeny, err.Error())
		}
		deny = append(deny, hp)
	}
	if err := validateAllowPrivate(p.AllowPrivate); err != nil {
		// The address guard refuses every address in this case, so the
		// policy blocks every request rather than record it as allowed.
		return block(ReasonInvalidPrivate, err.Error())
	}

	defaultPort := 0
	switch req.Scheme {
	case "http":
		defaultPort = 80
	case "https":
		defaultPort = 443
	default:
		return block(ReasonBadScheme, "")
	}
	if req.Port < 1 || req.Port > 65535 {
		return block(ReasonBadPort, fmt.Sprint(req.Port))
	}
	if !isMethodToken(req.Method) {
		return block(ReasonBadMethod, "")
	}
	if req.Method == "CONNECT" {
		return block(ReasonConnect, "")
	}

	host, addr, err := CanonicalHost(req.Host)
	if err != nil {
		return block(ReasonBadHost, err.Error())
	}
	if host == LoopbackName {
		return decideLoopback(forward, deny, req)
	}
	if host == RegistryName {
		return decideRegistry(forward, deny, req)
	}
	if isBlockedName(host) {
		d := block(ReasonBlockedName, host)
		d.Host = host
		return d
	}
	for _, hp := range deny {
		if hp.matchDeny(host) {
			d := block(ReasonDenied, hp.String())
			d.Host = host
			return d
		}
	}
	if addr.IsValid() {
		if why := addressBlocked(addr, p.AllowPrivate); why != "" {
			d := block(ReasonBlockedAddress, why)
			d.Host = host
			return d
		}
		if p.Mode == ModeAllowlist {
			// Nothing else settles a rule whose host is an address. The stricter
			// reading: in allowlist mode a request must name a host.
			d := block(ReasonDirectAddress, host)
			d.Host = host
			return d
		}
	}

	path, err := readPath(req.Path)
	if err != nil {
		d := block(ReasonBadPath, err.Error())
		d.Host = host
		return d
	}
	d := decideRules(p, mode, host, req, defaultPort, path.canonical, path.segments)
	if path.split == nil || !d.Allowed {
		return d
	}
	// The upstream server may read an encoded slash either way, so both
	// readings must get the same decision from the same rule.
	other := decideRules(p, mode, host, req, defaultPort, path.canonical, path.split)
	if !other.Allowed || other == d {
		return other
	}
	d = block(ReasonBadPath, "an encoded / makes different rules match")
	d.Host = host
	d.Path = path.canonical
	return d
}

// decideRules decides on the rules of p for one reading of the path. mode is
// the policy's own mode, before Effective; path is what the decision records.
func decideRules(p Policy, mode Mode, host string, req Request, defaultPort int, path string, segments []string) Decision {
	// A near miss is a request that a rule matches on host but not on
	// everything else. The strongest near miss gives the reason.
	nearMiss := ReasonNoRule
	detail := ""
	rank := func(r Reason) int {
		switch r {
		case ReasonCleartext:
			return 4
		case ReasonBodyTooLarge:
			return 3
		case ReasonOutsideRule:
			return 2
		case ReasonWebSocketDenied:
			return 1
		}
		return 0
	}
	for i := range p.Rules {
		r := &p.Rules[i]
		res, limit, why := matchRule(r, p.Mode, host, req, defaultPort, segments)
		miss := ReasonNoRule
		switch res {
		case matchYes:
			return Decision{
				Allowed: true, Reason: ReasonRuleMatched, RuleID: r.ID,
				Credential: r.Credential, Schema: r.Schema, ModelGateway: r.ModelGateway, MaxRequestBytes: limit,
				Host: host, Path: path,
			}
		case matchCleartext:
			miss = ReasonCleartext
		case matchTooLarge:
			miss = ReasonBodyTooLarge
		case matchOutsideRule:
			miss = ReasonOutsideRule
		case matchNoWebSocket:
			miss = ReasonWebSocketDenied
		}
		if rank(miss) > rank(nearMiss) {
			nearMiss = miss
			detail = "rule " + r.ID + ": " + why
		}
	}

	// In open mode a request passes unless a rule that matches its host
	// refuses it. A rule refuses a request over its body size, and a rule
	// that names a schema or a credential refuses every request that misses
	// its method, path, port or scheme: otherwise the request would pass
	// without the rule's schema check (rules decide schemas in
	// both modes).
	if p.Mode == ModeOpen && rank(nearMiss) < rank(ReasonOutsideRule) {
		return Decision{
			Allowed: true, Reason: ReasonOpenMode, MaxRequestBytes: NoLimit,
			Host: host, Path: path,
		}
	}
	if nearMiss == ReasonOutsideRule && p.Mode == ModeAllowlist {
		// In allowlist mode no rule matches, as for any other miss.
		nearMiss = ReasonNoRule
	}
	if nearMiss == ReasonNoRule {
		detail = ""
		switch mode {
		case ModeBlocked:
			detail = "blocked mode: only the agent's own service"
		case ModeAgentMcp:
			detail = "agent-mcp mode: only the agent's own service and its MCP servers"
		}
	}
	d := block(nearMiss, detail)
	d.Host = host
	d.Path = path
	return d
}

// decideLoopback decides a request to LoopbackName. It is
// allowed only in ModeAgentMcp, over plain http, on a listed port, and never
// as a WebSocket upgrade: the forward carries plain HTTP exchanges and nothing
// else. No rule takes part.
func decideLoopback(p Policy, deny []hostPattern, req Request) Decision {
	refuse := func(why string) Decision {
		d := block(ReasonLoopbackDenied, why)
		d.Host = LoopbackName
		return d
	}
	for _, hp := range deny {
		if hp.matchDeny(LoopbackName) {
			d := block(ReasonDenied, hp.String())
			d.Host = LoopbackName
			return d
		}
	}
	if p.Mode != ModeAgentMcp {
		return refuse("only in agent-mcp mode")
	}
	if req.Scheme != "http" {
		return refuse("plain HTTP only")
	}
	// The registry cache is reached only through RegistryName, whose check
	// covers the registry hosts.
	if p.RegistryPort > 0 && req.Port == p.RegistryPort {
		return refuse(fmt.Sprintf("port %d is the registry cache", req.Port))
	}
	if !p.loopbackPortListed(req.Port) {
		return refuse(fmt.Sprintf("port %d is not forwarded", req.Port))
	}
	if req.WebSocket {
		return refuse("no upgrade")
	}
	path, _, err := CanonicalPath(req.Path)
	if err != nil {
		d := block(ReasonBadPath, err.Error())
		d.Host = LoopbackName
		return d
	}
	if req.BodyBytes != UnknownBodyBytes && (req.BodyBytes < 0 || req.BodyBytes > DefaultMaxRequestBytes) {
		d := block(ReasonBodyTooLarge, "size")
		d.Host = LoopbackName
		d.Path = path
		return d
	}
	// The body limit of the forward. The default rule limit.
	return Decision{
		Allowed: true, Reason: ReasonLoopback, RuleID: LoopbackRuleID(req.Port),
		MaxRequestBytes: DefaultMaxRequestBytes, Host: LoopbackName, Path: path,
	}
}

// decideRegistry decides a request to RegistryName. It is allowed
// only when the registry forward is on, over plain http on RegistryVMPort, for
// GET or HEAD with no body and no upgrade, and only when the same request to
// RegistryUpstreamHost over https would be allowed by p in its own mode. The
// answer to a refusal is the proxy's usual 403; the client then falls back to
// the registry itself, which the policy judges as any other host.
func decideRegistry(p Policy, deny []hostPattern, req Request) Decision {
	refuse := func(why string) Decision {
		d := block(ReasonRegistryDenied, why)
		d.Host = RegistryName
		return d
	}
	for _, hp := range deny {
		if hp.matchDeny(RegistryName) {
			d := block(ReasonDenied, hp.String())
			d.Host = RegistryName
			return d
		}
	}
	if p.RegistryPort <= 0 {
		return refuse("the registry cache is off")
	}
	if req.Scheme != "http" {
		return refuse("plain HTTP only")
	}
	if req.Port != RegistryVMPort {
		return refuse(fmt.Sprintf("port %d is not the registry port", req.Port))
	}
	if req.Method != "GET" && req.Method != "HEAD" {
		return refuse("read only")
	}
	if req.WebSocket {
		return refuse("no upgrade")
	}
	path, _, err := CanonicalPath(req.Path)
	if err != nil {
		d := block(ReasonBadPath, err.Error())
		d.Host = RegistryName
		return d
	}
	if req.BodyBytes != UnknownBodyBytes && req.BodyBytes != 0 {
		d := block(ReasonBodyTooLarge, "a read has no body")
		d.Host = RegistryName
		d.Path = path
		return d
	}
	// Only the registry API; not the helper's own pages.
	if bare, _, _ := strings.Cut(path, "?"); bare != "/v2" && !strings.HasPrefix(bare, "/v2/") {
		return refuse("registry API paths only")
	}
	// The cache is shared and cannot know the run's policy, so every host it
	// may contact must be allowed here, and none always-blocked: the registry for this request, the token service and each
	// pinned blob host.
	up := p
	up.RegistryPort = 0
	checks := []Request{{Scheme: "https", Host: RegistryUpstreamHost, Port: 443, Method: req.Method, Path: path}}
	checks = append(checks, Request{Scheme: "https", Host: RegistryTokenHost, Port: 443, Method: "GET", Path: "/token"})
	for _, h := range RegistryBlobHosts {
		checks = append(checks, Request{Scheme: "https", Host: h, Port: 443, Method: "GET", Path: "/"})
	}
	for _, c := range checks {
		if !Decide(up, c).Allowed {
			return refuse("the run's policy does not allow " + c.Host)
		}
	}
	return Decision{
		Allowed: true, Reason: ReasonRegistry, RuleID: RegistryRuleID,
		MaxRequestBytes: 0, Host: RegistryName, Path: path,
	}
}

// registryAllowed reports whether p could let a request through the registry
// forward: the forward is on and a plain GET of the API root of
// RegistryUpstreamHost would be allowed. It is a hint for a stream or a name,
// not a decision; Decide decides each request.
func registryAllowed(p Policy) bool {
	if p.RegistryPort <= 0 || !ValidMode(p.Mode) {
		return false
	}
	return Decide(p, Request{
		Scheme: "http", Host: RegistryName, Port: RegistryVMPort, Method: "GET", Path: "/v2/",
	}).Allowed
}

type matchResult int

const (
	matchNo matchResult = iota
	matchYes
	matchTooLarge
	matchNoWebSocket
	// matchOutsideRule: a rule that names a schema or a credential matches
	// the host, but not the port, method or path.
	matchOutsideRule
	// matchCleartext: a rule that names a credential matches the host, but
	// the request is plain http.
	matchCleartext
)

// guarded reports whether a rule carries a check that open mode must not
// skip: a schema or a credential.
func (r *Rule) guarded() bool { return r.Schema != "" || r.Credential != "" }

func matchRule(r *Rule, mode Mode, host string, req Request, defaultPort int, segments []string) (matchResult, int64, string) {
	if r.Protocol != "" && r.Protocol != ProtocolHTTP {
		return matchNo, 0, ""
	}
	hp, err := parseHostPattern(r.Host)
	if err != nil || !hp.matchRule(host) {
		return matchNo, 0, ""
	}
	miss := func(what string) (matchResult, int64, string) {
		if r.guarded() {
			return matchOutsideRule, 0, what
		}
		return matchNo, 0, ""
	}
	// A credential is never sent over plain http.
	if r.Credential != "" && req.Scheme != "https" {
		return matchCleartext, 0, "scheme"
	}
	port := r.Port
	if port == 0 {
		port = defaultPort
	}
	if port != req.Port {
		return miss("port")
	}
	found := len(r.Methods) == 0 && isDefaultMethod(req.Method)
	for _, m := range r.Methods {
		if m == req.Method {
			found = true
			break
		}
	}
	if !found {
		return miss("method")
	}
	if len(r.Paths) > 0 {
		found = false
		for _, p := range r.Paths {
			pat, err := parsePathPattern(p)
			if err == nil && matchPath(pat, segments) {
				found = true
				break
			}
		}
		if !found {
			return miss("path")
		}
	}
	limit := DefaultMaxRequestBytes
	if r.MaxRequestBytes != nil {
		limit = *r.MaxRequestBytes
		if limit < 0 {
			return miss("invalid maxRequestBytes")
		}
	}
	if req.BodyBytes != UnknownBodyBytes && (req.BodyBytes < 0 || req.BodyBytes > limit) {
		return matchTooLarge, 0, "size"
	}
	// WebSocket is relayed for websocket: true rules in allowlist
	// mode and for every host in open mode.
	if req.WebSocket && !r.WebSocket && mode == ModeAllowlist {
		return matchNoWebSocket, 0, "websocket"
	}
	return matchYes, limit, ""
}

// ReplaceRules returns old with each rule of repl put in the place of the rule
// with the same id, keeping its position. It refuses, and
// returns nothing, when an id is not in old, when an id is in keep (a rule
// that is not the agent's own), when an id repeats, or when a replacement
// names another credential or another host or port than the rule it replaces:
// only methods, paths, schema, size and websocket may differ.
func ReplaceRules(old, repl []Rule, keep map[string]bool) ([]Rule, error) {
	out := append([]Rule(nil), old...)
	done := map[string]bool{}
	for _, r := range repl {
		if done[r.ID] {
			return nil, fmt.Errorf("rule %s is given twice", r.ID)
		}
		done[r.ID] = true
		if keep[r.ID] {
			return nil, fmt.Errorf("rule %s is not an agent rule", r.ID)
		}
		at := -1
		for i := range out {
			if out[i].ID == r.ID {
				at = i
			}
		}
		if at < 0 {
			return nil, fmt.Errorf("rule %s is not in the policy", r.ID)
		}
		o := out[at]
		if o.Credential != r.Credential || o.Host != r.Host || o.Port != r.Port || o.Protocol != r.Protocol {
			return nil, fmt.Errorf("rule %s changes its credential, host, port or protocol", r.ID)
		}
		out[at] = r
	}
	return out, nil
}

// HostMayBeAllowed reports whether the allowlist could let a connection to
// host and port through: the host is not denied or blocked, is a name, and a
// rule names it on that port. It ignores methods and paths, which belong to
// single requests, and it is read as if the mode were allowlist. Anything it
// cannot read is false, so a caller that closes on false closes on doubt.
// In ModeBlocked only the agent's rules count (Policy.Effective).
func HostMayBeAllowed(p Policy, scheme, rawHost string, port int) bool {
	forward := p
	p = p.Effective()
	host, addr, err := CanonicalHost(rawHost)
	if err != nil || addr.IsValid() || isBlockedName(host) {
		return false
	}
	if host == LoopbackName {
		return scheme == "http" && forward.loopbackPortListed(port)
	}
	if host == RegistryName {
		return scheme == "http" && port == RegistryVMPort && registryAllowed(forward)
	}
	for _, d := range p.Deny {
		hp, err := parseHostPattern(d)
		if err != nil || hp.matchDeny(host) {
			return false
		}
	}
	def := 0
	switch scheme {
	case "http":
		def = 80
	case "https":
		def = 443
	default:
		return false
	}
	for i := range p.Rules {
		r := &p.Rules[i]
		if r.Protocol != "" && r.Protocol != ProtocolHTTP {
			continue
		}
		hp, err := parseHostPattern(r.Host)
		if err != nil || !hp.matchRule(host) {
			continue
		}
		rp := r.Port
		if rp == 0 {
			rp = def
		}
		if rp == port {
			return true
		}
	}
	return false
}

// SSHPort is the only port SSH passes on.
const SSHPort = 22

// SSHNamed reports whether the allowlist lets SSH reach host. A rule counts
// only when it names the host, writes port 22 itself and sets no limit: SSH
// is relayed unread, so no method, path, body size, WebSocket, schema or
// credential limit could hold inside it, and a rule that may allow only
// reading over HTTPS must not open writing. The default body limit, which
// every rule carries, is no limit. As HostMayBeAllowed, it reads the policy
// as allowlist, and anything it cannot read is false.
func SSHNamed(p Policy, rawHost string) bool {
	// This refuses a denied or blocked name, an address and the two forwards.
	if !HostMayBeAllowed(p, "https", rawHost, SSHPort) {
		return false
	}
	host, _, err := CanonicalHost(rawHost)
	if err != nil {
		return false
	}
	for _, r := range p.Effective().Rules {
		if r.Port != SSHPort || (r.Protocol != "" && r.Protocol != ProtocolHTTP) {
			continue
		}
		if len(r.Methods) != 0 || len(r.Paths) != 0 || r.Credential != "" || r.Schema != "" || r.WebSocket {
			continue
		}
		if r.MaxRequestBytes != nil && *r.MaxRequestBytes != DefaultMaxRequestBytes {
			continue
		}
		if hp, err := parseHostPattern(r.Host); err == nil && hp.matchRule(host) {
			return true
		}
	}
	return false
}

// HostNamed reports whether a rule of the effective policy names host, on any
// port. In ModeOpen every valid name is named. The DNS of av-netstack answers
// only these names while the mode is blocked. Anything it
// cannot read is false.
func HostNamed(p Policy, rawHost string) bool {
	if !ValidMode(p.Mode) {
		return false
	}
	host, addr, err := CanonicalHost(rawHost)
	if err != nil || addr.IsValid() {
		return false
	}
	if host == LoopbackName {
		return p.Mode == ModeAgentMcp && len(p.LoopbackPorts) > 0
	}
	if host == RegistryName {
		return registryAllowed(p)
	}
	p = p.Effective()
	if p.Mode == ModeOpen {
		return true
	}
	for i := range p.Rules {
		r := &p.Rules[i]
		if r.Protocol != "" && r.Protocol != ProtocolHTTP {
			continue
		}
		hp, err := parseHostPattern(r.Host)
		if err == nil && hp.matchRule(host) {
			return true
		}
	}
	return false
}

// Validate reports every part of the policy that Decide cannot read. Decide
// fails closed on these; a caller can show them when the policy is loaded.
func Validate(p Policy) []error {
	var out []error
	if !ValidMode(p.Mode) {
		out = append(out, fmt.Errorf("mode %q is not allowlist, open, blocked or agent-mcp", p.Mode))
	}
	if len(p.LoopbackPorts) > MaxLoopbackPorts {
		out = append(out, fmt.Errorf("more than %d loopback ports", MaxLoopbackPorts))
	}
	seen := map[int]bool{}
	for _, port := range p.LoopbackPorts {
		if port < MinLoopbackPort || port > 65535 || seen[port] {
			out = append(out, fmt.Errorf("loopback port %d is out of range or repeats", port))
		}
		seen[port] = true
		if p.RegistryPort != 0 && port == p.RegistryPort {
			out = append(out, fmt.Errorf("loopback port %d is the registry port", port))
		}
	}
	if p.RegistryPort != 0 && (p.RegistryPort < MinLoopbackPort || p.RegistryPort > 65535) {
		out = append(out, fmt.Errorf("registry port %d is out of range", p.RegistryPort))
	}
	for _, d := range p.Deny {
		if _, err := parseHostPattern(d); err != nil {
			out = append(out, fmt.Errorf("deny %q: %w", d, err))
		}
	}
	for _, pr := range p.AllowPrivate {
		if err := validateAllowPrivate([]netip.Prefix{pr}); err != nil {
			out = append(out, fmt.Errorf("allowPrivate: %w", err))
		}
	}
	for _, r := range p.Rules {
		if IsReservedRuleID(r.ID) {
			out = append(out, fmt.Errorf("rule %q: the id prefixes %s and %s are reserved", r.ID, LoopbackRulePrefix, RegistryRuleID))
		}
		if NamesReservedHost(r.Host) {
			out = append(out, fmt.Errorf("rule %q: the host %s is reserved", r.ID, RegistryName))
		}
		if _, err := parseHostPattern(r.Host); err != nil {
			out = append(out, fmt.Errorf("rule %q host: %w", r.ID, err))
		}
		if r.Protocol != "" && r.Protocol != ProtocolHTTP && r.Protocol != ProtocolTCP {
			out = append(out, fmt.Errorf("rule %q: protocol %q", r.ID, r.Protocol))
		}
		if r.Port < 0 || r.Port > 65535 {
			out = append(out, fmt.Errorf("rule %q: port %d", r.ID, r.Port))
		}
		for _, m := range r.Methods {
			if !isMethodToken(m) {
				out = append(out, fmt.Errorf("rule %q: method %q", r.ID, m))
			}
		}
		for _, p := range r.Paths {
			if _, err := parsePathPattern(p); err != nil {
				out = append(out, fmt.Errorf("rule %q path %q: %w", r.ID, p, err))
			}
		}
		if r.MaxRequestBytes != nil && *r.MaxRequestBytes < 0 {
			out = append(out, fmt.Errorf("rule %q: negative maxRequestBytes", r.ID))
		}
	}
	return out
}
