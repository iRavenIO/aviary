package wire

import (
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/netcheck"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
)

// Network modes (run.network.mode).
const (
	ModeAllowlist = "allowlist"
	ModeOpen      = "open"
	// ModeBlocked: only the agent's own rules hold.
	ModeBlocked = "blocked"
	// ModeAgentMcp: blocked plus the hosts of the run's MCP
	// servers and the Mac loopback forwards.
	ModeAgentMcp = "agent-mcp"
)

// MaxLoopbackPorts bounds loopbackPorts (policy.MaxLoopbackPorts).
const MaxLoopbackPorts = 32

// checkMcpFields refuses MCP rule ids and loopback ports outside mode
// agent-mcp, and a port list that is too long, out of range or repeats.
func checkMcpFields(mode string, mcpRuleIDs []string, ports []int) error {
	if mode != ModeAgentMcp {
		if len(mcpRuleIDs) > 0 {
			return invalid("mcpRuleIds", "only with mode agent-mcp")
		}
		if len(ports) > 0 {
			return invalid("loopbackPorts", "only with mode agent-mcp")
		}
		return nil
	}
	if err := checkList("loopbackPorts", len(ports), MaxLoopbackPorts); err != nil {
		return err
	}
	seen := make(map[int]bool, len(ports))
	for i, port := range ports {
		f := "loopbackPorts[" + strconv.Itoa(i) + "]"
		if port < 1 || port > 65535 {
			return invalid(f, "not a port")
		}
		// Review of group 1, point d: see policy.MinLoopbackPort.
		if port < policy.MinLoopbackPort {
			return invalid(f, "a system port below 1024")
		}
		if seen[port] {
			return invalid(f, "duplicate port")
		}
		seen[port] = true
	}
	return nil
}

// Rule is one network rule (schemas/rule.schema.json). aviaryd
// fills every default before it sends a rule, so maxRequestBytes is always
// present.
type Rule struct {
	ID       string `json:"id"`
	Name     string `json:"name,omitempty"`
	Protocol string `json:"protocol"`
	Host     string `json:"host"`
	// Port 0 means the rule does not name a port.
	Port            int      `json:"port,omitempty"`
	Methods         []string `json:"methods,omitempty"`
	Paths           []string `json:"paths,omitempty"`
	Credential      string   `json:"credential,omitempty"`
	MaxRequestBytes int64    `json:"maxRequestBytes"`
	WebSocket       bool     `json:"websocket,omitempty"`
	Schema          string   `json:"schema,omitempty"`
	// ModelGateway says that the host is a model gateway in the place of a provider.
	ModelGateway ModelGateway `json:"modelGateway,omitempty,omitzero"`
}

// ModelGateway is what av-proxy must know of a model gateway: the provider whose API it speaks, what stands before the paths, and
// what each call says about the run.
type ModelGateway struct {
	For     string `json:"for"`
	Base    string `json:"base,omitempty"`
	Run     string `json:"run"`
	Ceiling int64  `json:"ceiling,omitempty"`
}

func (g ModelGateway) validate(f string, r Rule) error {
	if g == (ModelGateway{}) {
		return nil
	}
	// The key goes to this host alone, so it is one name, and a call that is not checked has no place there.
	if strings.Contains(r.Host, "*") || r.Schema == "" || len(r.Paths) == 0 {
		return invalid(f, "a model gateway needs one host, paths and a schema")
	}
	if err := checkHostPattern(f+".for", g.For); err != nil || strings.Contains(g.For, "*") {
		return invalid(f+".for", "not a host")
	}
	if g.Base != "" && !gatewayBaseRE.MatchString(g.Base) || len(g.Base) > MaxPathBytes {
		return invalid(f+".base", "not a path")
	}
	for _, p := range r.Paths {
		if !strings.HasPrefix(p, g.Base+"/") {
			return invalid(f+".base", "a path of the rule does not begin with it")
		}
	}
	if !gatewayRunRE.MatchString(g.Run) {
		return invalid(f+".run", "not the id of a run")
	}
	if g.Ceiling < 0 || g.Ceiling > MaxSafeInteger {
		return invalid(f+".ceiling", "not from 0 to 2^53 - 1")
	}
	return nil
}

// Validate checks the rule.
func (r Rule) Validate() error { return r.validate("rule") }

func (r Rule) validate(f string) error {
	if err := checkIdentifier(f+".id", r.ID, true); err != nil {
		return err
	}
	// Review of group 1, point b: the ids of the Mac loopback forward are
	// reserved, so no rule of the config or the agent can carry one.
	if strings.HasPrefix(r.ID, policy.LoopbackRulePrefix) {
		return invalid(f+".id", "the prefix "+policy.LoopbackRulePrefix+" is reserved")
	}
	// The id of the registry forward is reserved the same way.
	if policy.IsReservedRuleID(r.ID) {
		return invalid(f+".id", "the prefix "+policy.RegistryRuleID+" is reserved")
	}
	if err := checkText(f+".name", r.Name, MaxRuleNameBytes, false); err != nil {
		return err
	}
	// Version 1 has no tcp rules and the
	// version gate refuses the key, so the wire refuses them too.
	if err := oneOf(f+".protocol", r.Protocol, "http"); err != nil {
		return err
	}
	if err := checkHostPattern(f+".host", r.Host); err != nil {
		return err
	}
	// No rule may name the registry forward's name, so only the
	// forward's own check can allow it.
	if policy.NamesReservedHost(r.Host) {
		return invalid(f+".host", "the name "+policy.RegistryName+" is reserved")
	}
	if err := checkPort(f+".port", r.Port, false); err != nil {
		return err
	}
	if err := checkList(f+".methods", len(r.Methods), MaxMethods); err != nil {
		return err
	}
	for i, m := range r.Methods {
		if err := checkPattern(f+".methods["+strconv.Itoa(i)+"]", m, MaxMethodBytes, methodRE, true); err != nil {
			return err
		}
	}
	if err := checkList(f+".paths", len(r.Paths), MaxPaths); err != nil {
		return err
	}
	for i, p := range r.Paths {
		if err := checkPattern(f+".paths["+strconv.Itoa(i)+"]", p, MaxPathBytes, pathPatternRE, true); err != nil {
			return err
		}
	}
	if err := checkIdentifier(f+".credential", r.Credential, false); err != nil {
		return err
	}
	if r.MaxRequestBytes < 0 || r.MaxRequestBytes > MaxSafeInteger {
		return invalid(f+".maxRequestBytes", "not from 0 to 2^53 - 1")
	}
	if err := checkIdentifier(f+".schema", r.Schema, false); err != nil {
		return err
	}
	return r.ModelGateway.validate(f+".modelGateway", r)
}

// Policy is what av-proxy and av-injector decide with.
type Policy struct {
	Rules []Rule `json:"rules"`
	// Deny is run.network.deny, the always-blocked hosts.
	Deny []string `json:"deny"`
	// AllowPrivate is run.network.allowPrivate, CIDR ranges.
	AllowPrivate []string `json:"allowPrivate"`
	// Bypass is run.network.tlsPassthrough, the bypass list: host
	// patterns whose TLS on port 443 is relayed unread.
	Bypass []string `json:"bypass"`
}

func (p Policy) validate(f string) error {
	if err := checkList(f+".rules", len(p.Rules), MaxRules); err != nil {
		return err
	}
	seen := make(map[string]bool, len(p.Rules))
	for i, r := range p.Rules {
		if err := r.validate(f + ".rules[" + strconv.Itoa(i) + "]"); err != nil {
			return err
		}
		if seen[r.ID] {
			return invalid(f+".rules["+strconv.Itoa(i)+"].id", "duplicate rule id")
		}
		seen[r.ID] = true
	}
	if err := checkList(f+".deny", len(p.Deny), MaxDenyEntries); err != nil {
		return err
	}
	for i, h := range p.Deny {
		if err := checkHostPattern(f+".deny["+strconv.Itoa(i)+"]", h); err != nil {
			return err
		}
	}
	if err := checkList(f+".bypass", len(p.Bypass), MaxBypassEntries); err != nil {
		return err
	}
	for i, h := range p.Bypass {
		if err := checkBypassPattern(f+".bypass["+strconv.Itoa(i)+"]", h); err != nil {
			return err
		}
	}
	// The helpers do not trust the daemon's plan check.
	for i, r := range p.Rules {
		if why := BypassConflict(r, p.Bypass); why != "" {
			return invalid(f+".rules["+strconv.Itoa(i)+"]", "%s", why)
		}
	}
	return checkRanges(f+".allowPrivate", p.AllowPrivate)
}

func checkRanges(f string, ranges []string) error {
	if err := checkList(f, len(ranges), MaxRanges); err != nil {
		return err
	}
	for i, c := range ranges {
		if err := checkCIDR(f+"["+strconv.Itoa(i)+"]", c); err != nil {
			return err
		}
		// netcheck refuses every address when one entry lies outside the
		// ranges allowPrivate may open, so the wire refuses it here. 100.64.0.0/10 is not one of them.
		p, perr := netip.ParsePrefix(c)
		if perr != nil || netcheck.ValidateAllowPrivate([]netip.Prefix{p}) != nil {
			return invalid(f+"["+strconv.Itoa(i)+"]", "not inside a range allowPrivate may open")
		}
	}
	return nil
}

// Start is the first control message of av-netstack, and the second of
// av-proxy after its CA key.
type Start struct {
	Mode string `json:"mode"`
	// Names are the host names and patterns av-netstack answers for.
	Names  []string `json:"names"`
	Policy Policy   `json:"policy"`
	// AgentRuleIDs are the ids of the agent's own rules in Policy.Rules. Mode blocked lets only these rules match. Optional: a
	// start without it has none, and a blocked start without it allows
	// nothing.
	AgentRuleIDs []string `json:"agentRuleIds,omitempty"`
	// McpRuleIDs are the ids of the rules in Policy.Rules for the hosts of
	// the run's MCP servers. Only with mode agent-mcp.
	McpRuleIDs []string `json:"mcpRuleIds,omitempty"`
	// LoopbackPorts are the Mac loopback ports the forward may reach. Only
	// with mode agent-mcp.
	LoopbackPorts []int `json:"loopbackPorts,omitempty"`
	// RegistryPort is the Mac loopback port of av-registry, or 0
	// when the registry forward is off. It holds in every mode.
	RegistryPort int `json:"registryPort,omitempty"`
	// Fold is how av-proxy folds the finished turns of a model request: one of FoldModes.
	// Optional: empty, "off" or any other value does not fold (FoldModeOf).
	Fold string `json:"fold,omitempty"`
	// MaxModelCalls is how many calls to a model av-proxy lets pass in this run (run.maxModelCalls). 0 is no limit.
	MaxModelCalls int `json:"maxModelCalls,omitempty"`
}

// MostModelCalls is the highest limit that a start can name.
const MostModelCalls = 1_000_000

// Type returns TypeStart.
func (Start) Type() Type { return TypeStart }

// Validate checks the message.
func (m Start) Validate() error {
	if err := oneOf("mode", m.Mode, ModeAllowlist, ModeOpen, ModeBlocked, ModeAgentMcp); err != nil {
		return err
	}
	if err := checkRuleIDs("agentRuleIds", m.AgentRuleIDs, m.Policy.Rules, true); err != nil {
		return err
	}
	if err := checkMcpFields(m.Mode, m.McpRuleIDs, m.LoopbackPorts); err != nil {
		return err
	}
	if err := checkRuleIDs("mcpRuleIds", m.McpRuleIDs, m.Policy.Rules, true); err != nil {
		return err
	}
	if m.MaxModelCalls < 0 || m.MaxModelCalls > MostModelCalls {
		return invalid("maxModelCalls", "not a limit from 1 to 1000000")
	}
	if m.RegistryPort != 0 && (m.RegistryPort < policy.MinLoopbackPort || m.RegistryPort > 65535) {
		return invalid("registryPort", "not a loopback port of 1024 or above")
	}
	// The cache is never a loopback-forward port.
	if m.RegistryPort != 0 && slices.Contains(m.LoopbackPorts, m.RegistryPort) {
		return invalid("registryPort", "also a loopback port")
	}
	if err := checkList("names", len(m.Names), MaxNames); err != nil {
		return err
	}
	for i, n := range m.Names {
		if err := checkHostPattern("names["+strconv.Itoa(i)+"]", n); err != nil {
			return err
		}
	}
	return m.Policy.validate("policy")
}

// checkRuleIDs refuses a list that is too long, an id that is not a valid id
// or repeats, and, when inPolicy is set, an id that names no rule of rules.
func checkRuleIDs(field string, ids []string, rules []Rule, inPolicy bool) error {
	if err := checkList(field, len(ids), MaxRules); err != nil {
		return err
	}
	have := make(map[string]bool, len(rules))
	for _, r := range rules {
		have[r.ID] = true
	}
	seen := make(map[string]bool, len(ids))
	for i, id := range ids {
		f := field + "[" + strconv.Itoa(i) + "]"
		if err := checkIdentifier(f, id, true); err != nil {
			return err
		}
		if seen[id] {
			return invalid(f, "duplicate rule id")
		}
		seen[id] = true
		if inPolicy && !have[id] {
			return invalid(f, "names no rule of the policy")
		}
	}
	return nil
}

// wireBody sends empty lists as [] because the decoder refuses null.
func (m Start) wireBody() any {
	m.Names = nonNil(m.Names)
	m.Policy.Rules = nonNil(m.Policy.Rules)
	m.Policy.Deny = nonNil(m.Policy.Deny)
	m.Policy.AllowPrivate = nonNil(m.Policy.AllowPrivate)
	m.Policy.Bypass = nonNil(m.Policy.Bypass)
	return m
}

func nonNil[T any](s []T) []T {
	if s == nil {
		return []T{}
	}
	return s
}

// AllowRule pushes one rule the person allowed during the run.
type AllowRule struct {
	Rule Rule `json:"rule"`
}

// Type returns TypeAllowRule.
func (AllowRule) Type() Type { return TypeAllowRule }

// Validate checks the message.
func (m AllowRule) Validate() error { return m.Rule.validate("rule") }

func (m AllowRule) wireBody() any { return m }

// RemoveRule takes back one rule that an allow-rule added during the run. The id follows the rules of a rule id.
type RemoveRule struct {
	ID string `json:"id"`
}

// Type returns TypeRemoveRule.
func (RemoveRule) Type() Type { return TypeRemoveRule }

// Validate checks the message.
func (m RemoveRule) Validate() error { return checkIdentifier("id", m.ID, true) }

func (m RemoveRule) wireBody() any { return m }

// SetMode switches the network mode of the run. It holds for
// new connections and new requests, and for this run only.
//
// AgentRules are the agent's own rules as they would be at a start
// in the new mode, with the ids they have now. The field is required; the
// array may be empty.
//
// McpRuleIDs and LoopbackPorts are only for mode agent-mcp:
// the ids of rules of the policy in force for the hosts of the run's MCP
// servers, and the Mac loopback ports the forward may reach. The proxy refuses
// an id that names no rule it holds.
type SetMode struct {
	Mode          string   `json:"mode"`
	AgentRules    []Rule   `json:"agentRules"`
	McpRuleIDs    []string `json:"mcpRuleIds,omitempty"`
	LoopbackPorts []int    `json:"loopbackPorts,omitempty"`
}

// Type returns TypeSetMode.
func (SetMode) Type() Type { return TypeSetMode }

// Validate checks the message.
func (m SetMode) Validate() error {
	if err := oneOf("mode", m.Mode, ModeAllowlist, ModeOpen, ModeBlocked, ModeAgentMcp); err != nil {
		return err
	}
	if err := checkMcpFields(m.Mode, m.McpRuleIDs, m.LoopbackPorts); err != nil {
		return err
	}
	if err := checkRuleIDs("mcpRuleIds", m.McpRuleIDs, nil, false); err != nil {
		return err
	}
	if err := checkList("agentRules", len(m.AgentRules), MaxRules); err != nil {
		return err
	}
	seen := map[string]bool{}
	for i, r := range m.AgentRules {
		f := "agentRules[" + strconv.Itoa(i) + "]"
		if err := r.validate(f); err != nil {
			return err
		}
		if seen[r.ID] {
			return invalid(f+".id", "duplicate rule id")
		}
		seen[r.ID] = true
	}
	return nil
}

// wireBody sends an empty list as [] because the decoder refuses null.
func (m SetMode) wireBody() any {
	m.AgentRules = nonNil(m.AgentRules)
	return m
}

// Stop asks a helper to finish. Reason is for its log.
type Stop struct {
	Reason string `json:"reason,omitempty"`
}

// Type returns TypeStop.
func (Stop) Type() Type { return TypeStop }

// Validate checks the message.
func (m Stop) Validate() error { return checkText("reason", m.Reason, MaxReasonBytes, false) }

func (m Stop) wireBody() any { return m }

// Credential kinds.
const (
	// CredentialHeader puts the secret in a header, after Prefix.
	CredentialHeader = "header"
	// CredentialBasic is the password of HTTP basic auth.
	CredentialBasic = "basic"
	// CredentialAuthorization is a key in the authorization field: alone, after "Bearer" or
	// "token", or as the user or the password of HTTP basic auth.
	CredentialAuthorization = "authorization"
)

// Credential is one slot of the run, with its secret and its placeholder.
type Credential struct {
	Slot string
	Kind string
	// Header is the header the placeholder arrives in and the secret goes
	// into, lower case, for kind header.
	Header string
	// Prefix comes before the value in the header, such as "Bearer ".
	Prefix string
	// Placeholder is what the VM holds instead of the secret.
	Placeholder string
	Secret      Secret
	// Hosts are the only hosts the secret may go to. Empty: the one host of the rules that
	// name the slot.
	Hosts []string
	// AskHosts are the hosts out of Hosts for which the person is asked first.
	AskHosts []string
}

type credentialWire struct {
	Slot        string `json:"slot"`
	Kind        string `json:"kind"`
	Header      string `json:"header,omitempty"`
	Prefix      string `json:"prefix,omitempty"`
	Placeholder string `json:"placeholder"`
	Secret      string `json:"secret"`

	Hosts    []string `json:"hosts,omitempty"`
	AskHosts []string `json:"askHosts,omitempty"`
}

func (c Credential) validate(f string) error {
	if err := checkIdentifier(f+".slot", c.Slot, true); err != nil {
		return err
	}
	if err := oneOf(f+".kind", c.Kind, CredentialHeader, CredentialBasic, CredentialAuthorization); err != nil {
		return err
	}
	switch c.Kind {
	case CredentialHeader:
		if err := checkPattern(f+".header", c.Header, MaxHeaderNameBytes, headerNameRE, true); err != nil {
			return err
		}
		if len(c.Prefix) > MaxPrefixBytes {
			return invalid(f+".prefix", "longer than %d bytes", MaxPrefixBytes)
		}
		if !asciiPrintable(c.Prefix) {
			return invalid(f+".prefix", "a byte outside printable ASCII")
		}
	case CredentialBasic, CredentialAuthorization:
		if c.Header != "" || c.Prefix != "" {
			return invalid(f, "%s credential with a header or prefix", c.Kind)
		}
	}
	if c.Kind == CredentialAuthorization && len(c.Hosts) == 0 {
		return invalid(f+".hosts", "an authorization credential without a host")
	}
	if err := checkList(f+".hosts", len(c.Hosts), MaxCredentialHosts); err != nil {
		return err
	}
	for i, h := range c.Hosts {
		if err := checkPattern(f+".hosts["+strconv.Itoa(i)+"]", h, MaxHostBytes, hostPatternRE, true); err != nil {
			return err
		}
		if strings.HasPrefix(h, "*.") {
			return invalid(f+".hosts["+strconv.Itoa(i)+"]", "a wildcard")
		}
	}
	for i, h := range c.AskHosts {
		if !slices.Contains(c.Hosts, h) {
			return invalid(f+".askHosts["+strconv.Itoa(i)+"]", "not one of the hosts")
		}
	}
	if err := checkList(f+".askHosts", len(c.AskHosts), MaxCredentialHosts); err != nil {
		return err
	}
	if err := checkText(f+".placeholder", c.Placeholder, MaxPlaceholderBytes, true); err != nil {
		return err
	}
	if len(c.Placeholder) < MinPlaceholderBytes || strings.ContainsAny(c.Placeholder, " :") {
		return invalid(f+".placeholder", "shorter than %d bytes, or holds a space or colon", MinPlaceholderBytes)
	}
	if err := checkSecret(f+".secret", c.Secret); err != nil {
		return err
	}
	if c.Secret.Len() > 0 && string(c.Secret.Reveal()) == c.Placeholder {
		return invalid(f+".secret", "equals the placeholder")
	}
	return nil
}

// checkSecret applies the checks of a credential secret: not empty, at most
// MaxCredentialBytes, printable ASCII. The error never quotes the value.
func checkSecret(f string, s Secret) error {
	if s.Len() == 0 {
		return invalid(f, "empty")
	}
	if s.Len() > MaxCredentialBytes {
		return invalid(f, "longer than %d bytes", MaxCredentialBytes)
	}
	// A secret goes into a header: a control character there would split
	// the request. A colon would split a basic auth pair only in the user
	// part, so it is allowed in the password.
	if !asciiPrintable(string(s.Reveal())) {
		return invalid(f, "a byte outside printable ASCII")
	}
	return nil
}

// GivenCredential is a slot whose value is not in the frame: av-injector
// reads it from a file of its own pod, or nobody here has it: with OnMac the
// call goes over the line to the Mac of the person, which adds the value (docs/adr/0025).
// It is a slot of kind header. A Mac never sends one.
type GivenCredential struct {
	Slot        string `json:"slot"`
	Header      string `json:"header"`
	Prefix      string `json:"prefix,omitempty"`
	Placeholder string `json:"placeholder"`
	OnMac       bool   `json:"onMac,omitempty"`
}

// InjectorConfig is the first control message of av-injector.
type InjectorConfig struct {
	Credentials []Credential
	// Given are the slots whose values av-injector reads itself, on a cluster.
	Given []GivenCredential
	// AllowPrivate is run.network.allowPrivate, CIDR ranges.
	AllowPrivate []string
	// BlockRanges is the number of firewall ranges the block-ranges frames
	// after this one carry, 0 for none. av-injector refuses the start when
	// the frames bring another number, so a lost frame fails the run. The field is required on the wire.
	BlockRanges int
	// CloneRules are the ids of allow-rules to come: those of the run's own
	// clone of a private repository, on a cluster. While they are there, a
	// request that one of them allows and that only fetches gets the login
	// that the injector was started with. A Mac never sends them.
	CloneRules []string
	// Exceptions are services inside the ranges of the cluster that the administrator opened, on a
	// cluster. One opens nothing but the way: the rules of the run decide as for every host. Closed are
	// the addresses that no exception opens. A Mac never sends either.
	Exceptions []Exception
	Closed     []string
}

// Exception is one host, by its name, and one port.
type Exception struct {
	Host string `json:"host"`
	Port int    `json:"port"`
}

// MaxExceptions limits the exceptions, and MaxClosed what they never open.
const (
	MaxExceptions = 32
	MaxClosed     = 8192
)

func (m InjectorConfig) checkExceptions() error {
	if err := checkList("exceptions", len(m.Exceptions), MaxExceptions); err != nil {
		return err
	}
	if err := checkList("closed", len(m.Closed), MaxClosed); err != nil {
		return err
	}
	if len(m.Exceptions) > 0 && len(m.Closed) == 0 {
		return invalid("closed", "empty beside an exception")
	}
	for i, e := range m.Exceptions {
		f := "exceptions[" + strconv.Itoa(i) + "]"
		if err := checkHostPattern(f+".host", e.Host); err != nil {
			return err
		}
		if _, err := netip.ParseAddr(e.Host); err == nil || strings.HasPrefix(e.Host, "*") {
			return invalid(f+".host", "not the name of one host")
		}
		if e.Port < 1 || e.Port > 65535 {
			return invalid(f+".port", "not from 1 to 65535")
		}
	}
	for i, c := range m.Closed {
		if p, err := netip.ParsePrefix(c); err != nil || p.Addr().Is4In6() || p.Masked() != p {
			return invalid("closed["+strconv.Itoa(i)+"]", "not a range of addresses")
		}
	}
	return nil
}

type injectorConfigWire struct {
	Credentials  []credentialWire `json:"credentials"`
	AllowPrivate []string         `json:"allowPrivate"`
	BlockRanges  int              `json:"blockRanges"`
	CloneRules   []string         `json:"cloneRules,omitempty"`
	Exceptions   []Exception      `json:"exceptions,omitempty"`
	Closed       []string         `json:"closed,omitempty"`
	// Last, and left out when empty: the frame of a Mac is as it was.
	Given []GivenCredential `json:"given,omitempty"`
}

// Type returns TypeInjectorConfig.
func (InjectorConfig) Type() Type { return TypeInjectorConfig }

// Validate checks the message.
func (m InjectorConfig) Validate() error {
	if err := checkList("credentials", len(m.Credentials), MaxCredentials); err != nil {
		return err
	}
	if err := checkList("cloneRules", len(m.CloneRules), 2); err != nil {
		return err
	}
	for i, id := range m.CloneRules {
		if err := checkIdentifier("cloneRules["+strconv.Itoa(i)+"]", id, true); err != nil {
			return err
		}
	}
	if err := m.checkExceptions(); err != nil {
		return err
	}
	slots := map[string]bool{}
	placeholders := map[string]bool{}
	for i, c := range m.Credentials {
		f := "credentials[" + strconv.Itoa(i) + "]"
		if err := c.validate(f); err != nil {
			return err
		}
		if slots[c.Slot] {
			return invalid(f+".slot", "duplicate slot")
		}
		if placeholders[c.Placeholder] {
			return invalid(f+".placeholder", "duplicate placeholder")
		}
		slots[c.Slot], placeholders[c.Placeholder] = true, true
	}
	if err := checkList("given", len(m.Credentials)+len(m.Given), MaxCredentials); err != nil {
		return err
	}
	for i, g := range m.Given {
		f := "given[" + strconv.Itoa(i) + "]"
		// The checks of a header credential. The value is checked where it is read.
		if err := (Credential{Slot: g.Slot, Kind: CredentialHeader, Header: g.Header, Prefix: g.Prefix,
			Placeholder: g.Placeholder, Secret: NewSecret([]byte("-"))}).validate(f); err != nil {
			return err
		}
		if slots[g.Slot] {
			return invalid(f+".slot", "duplicate slot")
		}
		if placeholders[g.Placeholder] {
			return invalid(f+".placeholder", "duplicate placeholder")
		}
		slots[g.Slot], placeholders[g.Placeholder] = true, true
	}
	if m.BlockRanges < 0 || m.BlockRanges > MaxBlockRanges {
		return invalid("blockRanges", "not from 0 to %d (the limit MaxBlockRanges)", MaxBlockRanges)
	}
	return checkRanges("allowPrivate", m.AllowPrivate)
}

// Wipe overwrites every secret of the message.
func (m InjectorConfig) Wipe() {
	for _, c := range m.Credentials {
		c.Secret.Wipe()
	}
}

func (m InjectorConfig) wireBody() any {
	w := injectorConfigWire{Credentials: make([]credentialWire, len(m.Credentials)), AllowPrivate: nonNil(m.AllowPrivate), BlockRanges: m.BlockRanges, CloneRules: m.CloneRules,
		Exceptions: m.Exceptions, Closed: m.Closed, Given: m.Given}
	for i, c := range m.Credentials {
		w.Credentials[i] = credentialWire{
			Slot: c.Slot, Kind: c.Kind, Header: c.Header, Prefix: c.Prefix,
			Placeholder: c.Placeholder, Secret: string(c.Secret.Reveal()), Hosts: c.Hosts, AskHosts: c.AskHosts,
		}
	}
	return w
}

func decodeInjectorConfig(body []byte) (Message, error) {
	var w injectorConfigWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := InjectorConfig{Credentials: make([]Credential, len(w.Credentials)), AllowPrivate: w.AllowPrivate, BlockRanges: w.BlockRanges, CloneRules: w.CloneRules,
		Exceptions: w.Exceptions, Closed: w.Closed, Given: w.Given}
	for i, c := range w.Credentials {
		m.Credentials[i] = Credential{
			Slot: c.Slot, Kind: c.Kind, Header: c.Header, Prefix: c.Prefix,
			Placeholder: c.Placeholder, Secret: Secret{b: []byte(c.Secret)}, Hosts: c.Hosts, AskHosts: c.AskHosts,
		}
	}
	if err := m.Validate(); err != nil {
		m.Wipe()
		return nil, err
	}
	return m, nil
}

// SetCredential replaces the secret of one credential slot of the run, after
// the start: a linked sign-in token expires during
// a run. Slot and Secret have the form and the limits of one entry of
// InjectorConfig. The slot must be one the injector-config frame named; the
// injector checks that and that the secret is not the slot's placeholder,
// which the frame does not carry. Nothing else of the slot changes.
type SetCredential struct {
	Slot   string
	Secret Secret
}

type setCredentialWire struct {
	Slot   string `json:"slot"`
	Secret string `json:"secret"`
}

// Type returns TypeSetCredential.
func (SetCredential) Type() Type { return TypeSetCredential }

// Validate checks the message with the checks of a credential entry of
// InjectorConfig.
func (m SetCredential) Validate() error {
	if err := checkIdentifier("slot", m.Slot, true); err != nil {
		return err
	}
	return checkSecret("secret", m.Secret)
}

// Wipe overwrites the secret of the message.
func (m SetCredential) Wipe() { m.Secret.Wipe() }

func (m SetCredential) wireBody() any {
	return setCredentialWire{Slot: m.Slot, Secret: string(m.Secret.Reveal())}
}

func decodeSetCredential(body []byte) (Message, error) {
	var w setCredentialWire
	if err := decodeStrict(body, &w); err != nil {
		return nil, err
	}
	m := SetCredential{Slot: w.Slot, Secret: Secret{b: []byte(w.Secret)}}
	if err := m.Validate(); err != nil {
		m.Wipe()
		return nil, err
	}
	return m, nil
}

// Wiper is a message that holds a secret.
type Wiper interface {
	Wipe()
}

// WipeMessage wipes the secrets of m, if it holds any. A helper calls it on
// every message it refuses or does not take.
func WipeMessage(m Message) {
	if w, ok := m.(Wiper); ok {
		w.Wipe()
	}
}
