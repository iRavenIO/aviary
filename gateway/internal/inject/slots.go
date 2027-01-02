package inject

import (
	"bytes"
	"encoding/base64"
	"net/url"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// PlaceholderPrefix starts every placeholder. The injector
// looks for it as well as for each slot's own placeholder, since a slot may
// show the agent another prefix.
const PlaceholderPrefix = "avx_ph_"

// basicHeader is the field a basic credential travels in.
const basicHeader = "authorization"

// modelCredentialHeaders are the fields that carry a model API credential
// (x-api-key and Authorization).
var modelCredentialHeaders = []string{"x-api-key", "authorization"}

// slot is one credential slot of the run with its secret.
type slot struct {
	name        string
	kind        string
	header      string
	prefix      string
	placeholder string
	secret      []byte
	hosts       []string // the only hosts of the secret; empty: the host of the rules
	askHosts    []string // the hosts for which the person is asked first
	onMac       bool     // no value is here: the Mac of the person adds it, at the other end of the line
	// past holds the secrets set-credential replaced in this run, oldest
	// first, so an answer that echoes one is still masked. It is
	// guarded by Server.secretMu and wiped at the end of the run.
	past [][]byte
}

// Fixed reasons. They go into answers to av-proxy, records and log lines.
const (
	ReasonNotConfigured    = "network gateway is not configured yet"
	ReasonBusy             = "too many upstream connections"
	ReasonBadHeader        = "injector header refused"
	ReasonOtherRun         = "injector header names another run"
	ReasonDecisionDiffers  = "request differs from the injector's own decision"
	ReasonPlaceholder      = "placeholder sent outside the credential field of its rule"
	ReasonForeign          = "foreign credential: a credential other than the run's placeholder"
	ReasonSlotMissing      = "the rule's credential slot has no secret in this run"
	ReasonKeyRefused       = "the person did not allow this key for this server in this run"
	ReasonBodyTooLarge     = "body over the rule's limit"
	ReasonUpstreamRefused  = "upstream connection refused by the address check"
	ReasonUpstreamDial     = "upstream server could not be reached"
	ReasonUpstreamTLS      = "upstream certificate or TLS handshake refused"
	ReasonUpstreamAnswer   = "upstream answer refused"
	ReasonUpstreamTimeout  = "upstream server did not answer in time"
	ReasonNoLine           = "the line to the Mac of the person could not be used"
	ReasonRequestFailed    = "request from av-proxy ended early"
	ReasonAnswerEndedEarly = "answer ended early"
	ReasonCompressedAnswer = "upstream answer refused: compressed answer to a request that carried a secret"
)

// Alert details: fixed sentences, never a value.
const (
	detailPlaceholder = "a placeholder was sent outside the credential field of its rule"
	detailForeign     = "a credential other than the run's placeholder was sent in a credential field"
	detailCompressed  = "the answer to a request that carried a secret was compressed, so it was not relayed"
	detailAllowRule   = "an allow-rule that names a credential slot or replaces a credential rule was refused"
)

// verdict is the credential check of one request.
type verdict struct {
	// status and reason are set when the request is refused.
	status int
	reason string
	// alert is the alert kind of a refusal, or empty.
	alert string
	// swap is set when the secret goes into the request.
	swap *swap
}

// swap is a planned credential swap: the field index and its new value. An
// index below 0 is a field that the request does not have yet.
type swap struct {
	slot  *slot
	index int
	value string
	// basicPlain is user:secret, so an answer that echoes an encoded form of
	// the pair is masked too.
	basicPlain string
}

// checkCredentials applies the credential rules to the request head:
//   - the secret goes in only when the decision names the slot, the scheme
//     is https and the host is the slot's exact host;
//   - the slot's field may hold the run's placeholder in the slot's exact
//     form and nothing else; any other value there is a foreign credential;
//   - a placeholder anywhere else in the head is refused;
//   - on a model API rule (one with a schema) every credential field other
//     than the slot's is a foreign credential.
//
// A request on a credential rule with no credential field gets no secret.
// The caller holds s.secretMu for reading.
func (s *Server) checkCredentials(st *state, req *httpcanon.Request, d policy.Decision) verdict {
	var sl *slot
	if d.Credential != "" {
		sl = s.slots[d.Credential]
		if sl == nil {
			// A run using a removed slot gets 401 answers from the
			// gateway.
			return verdict{status: 401, reason: ReasonSlotMissing}
		}
	}
	slotIndex := -1
	if sl != nil {
		var idx []int
		for i, f := range req.Header {
			if f.Name == sl.header {
				idx = append(idx, i)
			}
		}
		if len(idx) > 1 {
			return verdict{status: 403, reason: ReasonForeign, alert: wire.AlertForeignCredential}
		}
		if len(idx) == 1 {
			slotIndex = idx[0]
			switch s.slotValue(sl, req.Header[slotIndex].Value) {
			case valuePlaceholder:
			case valueMisplaced:
				return verdict{status: 403, reason: ReasonPlaceholder, alert: wire.AlertPlaceholderMisuse}
			default:
				return verdict{status: 403, reason: ReasonForeign, alert: wire.AlertForeignCredential}
			}
		}
		if d.Schema != "" {
			for i, f := range req.Header {
				if i != slotIndex && contains(modelCredentialHeaders, f.Name) {
					return verdict{status: 403, reason: ReasonForeign, alert: wire.AlertForeignCredential}
				}
			}
		}
	}
	if s.hasPlaceholder(req.Target) {
		return verdict{status: 403, reason: ReasonPlaceholder, alert: wire.AlertPlaceholderMisuse}
	}
	for i, f := range req.Header {
		if i != slotIndex && s.hasPlaceholder(f.Value) {
			return verdict{status: 403, reason: ReasonPlaceholder, alert: wire.AlertPlaceholderMisuse}
		}
	}
	if slotIndex < 0 {
		if sl == nil {
			return verdict{swap: s.cloneSwap(st, req)}
		}
		return verdict{}
	}
	if req.Scheme != "https" || !sl.mayGoTo(req.Host, st.slotHost[sl.name]) {
		// The placeholder is on its way to a place its slot does not name.
		return verdict{status: 403, reason: ReasonPlaceholder, alert: wire.AlertPlaceholderMisuse}
	}
	sw := &swap{slot: sl, index: slotIndex}
	if sl.onMac {
		return verdict{swap: sw}
	}
	switch sl.kind {
	case wire.CredentialHeader:
		sw.value = sl.prefix + string(sl.secret)
	case wire.CredentialBasic:
		user, _, _ := decodeBasic(req.Header[slotIndex].Value)
		enc := base64.StdEncoding.EncodeToString([]byte(user + ":" + string(sl.secret)))
		sw.value = "Basic " + enc
		sw.basicPlain = user + ":" + string(sl.secret)
	case wire.CredentialAuthorization:
		sw.value, sw.basicPlain = sl.authorization(req.Header[slotIndex].Value)
	}
	return verdict{swap: sw}
}

// mayGoTo reports whether the slot's secret may go to host. The hosts of the slot itself decide;
// a slot without them goes only to ruleHost, the one host of the rules that name it.
func (sl *slot) mayGoTo(host, ruleHost string) bool {
	if len(sl.hosts) > 0 {
		return contains(sl.hosts, host)
	}
	return ruleHost != "" && host == ruleHost
}

// authorization is the field's value with the secret in the place of the placeholder, and
// user:password when it is basic auth. slotValue has accepted the value v.
func (sl *slot) authorization(v string) (value, basicPlain string) {
	secret := string(sl.secret)
	if user, pass, ok := decodeBasic(v); ok {
		if user == sl.placeholder {
			user = secret
		}
		if pass == sl.placeholder {
			pass = secret
		}
		plain := user + ":" + pass
		return "Basic " + base64.StdEncoding.EncodeToString([]byte(plain)), plain
	}
	return strings.TrimSuffix(v, sl.placeholder) + secret, ""
}

type slotValueKind int

const (
	valueForeign slotValueKind = iota
	valuePlaceholder
	valueMisplaced
)

// slotValue classifies the value of a slot's field.
func (s *Server) slotValue(sl *slot, v string) slotValueKind {
	switch sl.kind {
	case wire.CredentialHeader:
		if v == sl.prefix+sl.placeholder {
			return valuePlaceholder
		}
		if s.hasPlaceholder(v) {
			return valueMisplaced
		}
		return valueForeign
	case wire.CredentialBasic:
		user, pass, ok := decodeBasic(v)
		if !ok {
			if s.hasPlaceholder(v) {
				return valueMisplaced
			}
			return valueForeign
		}
		if s.hasPlaceholder(user) {
			return valueMisplaced
		}
		if pass == sl.placeholder {
			return valuePlaceholder
		}
		if s.hasPlaceholder(pass) {
			return valueMisplaced
		}
		return valueForeign
	case wire.CredentialAuthorization:
		if user, pass, ok := decodeBasic(v); ok {
			if pass == sl.placeholder && !s.hasPlaceholder(user) || user == sl.placeholder && !s.hasPlaceholder(pass) {
				return valuePlaceholder
			}
			if s.hasPlaceholder(user) || s.hasPlaceholder(pass) {
				return valueMisplaced
			}
			return valueForeign
		}
		if scheme, found := strings.CutSuffix(v, sl.placeholder); found {
			switch strings.ToLower(scheme) {
			case "", "bearer ", "token ":
				return valuePlaceholder
			}
		}
		if s.hasPlaceholder(v) {
			return valueMisplaced
		}
		return valueForeign
	}
	return valueForeign
}

// decodeBasic reads "Basic <base64 of user:password>" (RFC 7617). The
// scheme is matched without regard to case; the rest is strict.
func decodeBasic(v string) (user, pass string, ok bool) {
	scheme, token, found := strings.Cut(v, " ")
	if !found || !strings.EqualFold(scheme, "basic") || token == "" {
		return "", "", false
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(token)
	if err != nil {
		return "", "", false
	}
	user, pass, found = strings.Cut(string(raw), ":")
	if !found {
		return "", "", false
	}
	return user, pass, true
}

// hasPlaceholder reports whether v holds a placeholder of the run or the
// placeholder prefix, in any letter case and also after percent-decoding.
func (s *Server) hasPlaceholder(v string) bool {
	if s.containsNeedle([]byte(v)) {
		return true
	}
	if u, err := url.QueryUnescape(v); err == nil && s.containsNeedle([]byte(u)) {
		return true
	}
	if u, err := url.PathUnescape(v); err == nil && s.containsNeedle([]byte(u)) {
		return true
	}
	return false
}

func (s *Server) containsNeedle(b []byte) bool {
	low := bytes.ToLower(b)
	for _, n := range s.needles {
		if bytes.Contains(low, n) {
			return true
		}
	}
	return false
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}
