package inject

import (
	"bytes"
	"encoding/base64"
	"net/url"
	"strings"

	"gitlab.com/koushamad/aviary/gateway/internal/httpcanon"
	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// PlaceholderPrefix starts every placeholder of ruling G6. The injector
// looks for it as well as for each slot's own placeholder, since a slot may
// show the agent another prefix.
const PlaceholderPrefix = "avx_ph_"

// basicHeader is the field a basic credential travels in (amendment B3).
const basicHeader = "authorization"

// modelCredentialHeaders are the fields that carry a model API credential
// (spec 10.7: x-api-key and Authorization).
var modelCredentialHeaders = []string{"x-api-key", "authorization"}

// slot is one credential slot of the run with its secret.
type slot struct {
	name        string
	kind        string
	header      string
	prefix      string
	placeholder string
	secret      []byte
	// past holds the secrets set-credential replaced in this run, oldest
	// first, so an answer that echoes one is still masked (task R1). It is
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
	ReasonBodyTooLarge     = "body over the rule's limit"
	ReasonUpstreamRefused  = "upstream connection refused by the address check"
	ReasonUpstreamDial     = "upstream server could not be reached"
	ReasonUpstreamTLS      = "upstream certificate or TLS handshake refused"
	ReasonUpstreamAnswer   = "upstream answer refused"
	ReasonUpstreamTimeout  = "upstream server did not answer in time"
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

// swap is a planned credential swap: the field index and its new value.
type swap struct {
	slot  *slot
	index int
	value string
	// basicPlain is user:secret and user:placeholder, so an answer that
	// echoes an encoded form of the pair is masked too.
	basicPlain [2]string
}

// checkCredentials applies spec 7.8 and 10.7 to the request head:
//   - the secret goes in only when the decision names the slot, the scheme
//     is https and the host is the slot's exact host;
//   - the slot's field may hold the run's placeholder in the slot's exact
//     form and nothing else; any other value there is a foreign credential;
//   - a placeholder anywhere else in the head is refused;
//   - on a model API rule (one with a schema) every credential field other
//     than the slot's is a foreign credential (spec 7.8, survey G22).
//
// A request on a credential rule with no credential field gets no secret.
// The caller holds s.secretMu for reading.
func (s *Server) checkCredentials(st *state, req *httpcanon.Request, d policy.Decision) verdict {
	var sl *slot
	if d.Credential != "" {
		sl = s.slots[d.Credential]
		if sl == nil {
			// Spec 12.7: a run using a removed slot gets 401 answers from the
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
		return verdict{}
	}
	host := st.slotHost[sl.name]
	if req.Scheme != "https" || host == "" || req.Host != host {
		// The placeholder is on its way to a place its slot does not name.
		return verdict{status: 403, reason: ReasonPlaceholder, alert: wire.AlertPlaceholderMisuse}
	}
	sw := &swap{slot: sl, index: slotIndex}
	switch sl.kind {
	case wire.CredentialHeader:
		sw.value = sl.prefix + string(sl.secret)
	case wire.CredentialBasic:
		user, _, _ := decodeBasic(req.Header[slotIndex].Value)
		enc := base64.StdEncoding.EncodeToString([]byte(user + ":" + string(sl.secret)))
		sw.value = "Basic " + enc
		sw.basicPlain = [2]string{user + ":" + string(sl.secret), user + ":" + sl.placeholder}
	}
	return verdict{swap: sw}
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
