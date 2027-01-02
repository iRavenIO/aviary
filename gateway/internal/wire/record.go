package wire

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/x509"
	"encoding/pem"
	"net/netip"
	"strconv"
)

// Visibility words (AviaryKit Visibility).
const (
	VisibilityInspected    = "inspected"
	VisibilityMetadataOnly = "metadata-only"
	VisibilityBlocked      = "blocked"
	VisibilityDropped      = "dropped"
)

// Connection status words (AviaryKit ConnectionStatus).
const (
	StatusCompleted = "completed"
	StatusReset     = "reset"
	StatusRefused   = "refused"
	StatusBlocked   = "blocked"
	StatusTimedOut  = "timed-out"
)

// Exchange decisions.
const (
	DecisionAllowed = "allowed"
	DecisionBlocked = "blocked"
)

// Alert kinds.
const (
	// AlertPlaceholderMisuse: a placeholder was sent where its rule does
	// not allow it.
	AlertPlaceholderMisuse = "placeholder-misuse"
	// AlertForeignCredential: a credential other than the run's
	// placeholder was sent to a model API.
	AlertForeignCredential = "foreign-credential"
)

// 13.10 gives no value list for connections.protocol. The
// wire takes the stricter reading and accepts only the protocols v1 sees.
var connectionProtocols = []string{"http", "https", "ssh", "dns", "tcp", "udp"}

// SSHStream says which host the VM talks SSH to while the stream is open. ID is the connection id of the stream. It is no row in
// the database.
type SSHStream struct {
	ID   uint64 `json:"id"`
	Name string `json:"name"`
	Open bool   `json:"open"`
}

// Type returns TypeSSHStream.
func (SSHStream) Type() Type { return TypeSSHStream }

// Validate checks the record.
func (m SSHStream) Validate() error {
	if m.ID == 0 {
		return invalid("id", "zero")
	}
	if err := checkCount("id", m.ID); err != nil {
		return err
	}
	if err := checkHost("name", m.Name, true); err != nil {
		return err
	}
	if _, err := netip.ParseAddr(m.Name); err == nil {
		return invalid("name", "an address is not a host name")
	}
	return nil
}

func (m SSHStream) wireBody() any { return m }

// Bounds of the key exchange values of an ssh-session record.
const (
	MaxSSHHostKeyBytes   = 8 << 10
	MaxSSHSignatureBytes = 4 << 10
)

// SSHSession carries what the server of an announced SSH stream proved in its
// first key exchange: its host key blob and its signature
// blob over the exchange hash, both read in clear text. aviaryd signs a
// sign-in only for a session id that verifies against them. ID and Name are
// those of the ssh-stream record.
type SSHSession struct {
	ID        uint64 `json:"id"`
	Name      string `json:"name"`
	HostKey   []byte `json:"hostKey"`
	Signature []byte `json:"signature"`
}

// Type returns TypeSSHSession.
func (SSHSession) Type() Type { return TypeSSHSession }

// Validate checks the record.
func (m SSHSession) Validate() error {
	if err := (SSHStream{ID: m.ID, Name: m.Name}).Validate(); err != nil {
		return err
	}
	if len(m.HostKey) == 0 || len(m.HostKey) > MaxSSHHostKeyBytes {
		return invalid("hostKey", "empty or too long")
	}
	if len(m.Signature) == 0 || len(m.Signature) > MaxSSHSignatureBytes {
		return invalid("signature", "empty or too long")
	}
	return nil
}

func (m SSHSession) wireBody() any { return m }

// Connection is one row of the connections table, as a helper
// reports it. aviaryd adds runId. Times are microseconds since 1970.
type Connection struct {
	ID          uint64 `json:"id"`
	StartTs     int64  `json:"startTs"`
	EndTs       int64  `json:"endTs,omitempty"`
	Protocol    string `json:"protocol"`
	Visibility  string `json:"visibility"`
	Name        string `json:"name,omitempty"`
	Address     string `json:"address,omitempty"`
	Port        int    `json:"port,omitempty"`
	SNI         string `json:"sni,omitempty"`
	ALPN        string `json:"alpn,omitempty"`
	BytesUp     uint64 `json:"bytesUp"`
	BytesDown   uint64 `json:"bytesDown"`
	PacketsUp   uint64 `json:"packetsUp"`
	PacketsDown uint64 `json:"packetsDown"`
	Status      string `json:"status"`
	RuleID      string `json:"ruleId,omitempty"`
	Reason      string `json:"reason,omitempty"`
}

// Type returns TypeConnection.
func (Connection) Type() Type { return TypeConnection }

// Validate checks the record.
func (m Connection) Validate() error {
	if m.ID == 0 {
		return invalid("id", "zero")
	}
	if err := checkCount("id", m.ID); err != nil {
		return err
	}
	if err := checkTime("startTs", m.StartTs, true); err != nil {
		return err
	}
	if err := checkTime("endTs", m.EndTs, false); err != nil {
		return err
	}
	if m.EndTs != 0 && m.EndTs < m.StartTs {
		return invalid("endTs", "before startTs")
	}
	if err := oneOf("protocol", m.Protocol, connectionProtocols...); err != nil {
		return err
	}
	if err := oneOf("visibility", m.Visibility, VisibilityInspected, VisibilityMetadataOnly, VisibilityBlocked, VisibilityDropped); err != nil {
		return err
	}
	if err := checkHost("name", m.Name, false); err != nil {
		return err
	}
	if err := checkAddress("address", m.Address, false); err != nil {
		return err
	}
	if err := checkPort("port", m.Port, false); err != nil {
		return err
	}
	if err := checkHost("sni", m.SNI, false); err != nil {
		return err
	}
	if err := checkText("alpn", m.ALPN, MaxALPNBytes, false); err != nil {
		return err
	}
	if err := checkCounts(count{"bytesUp", m.BytesUp}, count{"bytesDown", m.BytesDown},
		count{"packetsUp", m.PacketsUp}, count{"packetsDown", m.PacketsDown}); err != nil {
		return err
	}
	if err := oneOf("status", m.Status, StatusCompleted, StatusReset, StatusRefused, StatusBlocked, StatusTimedOut); err != nil {
		return err
	}
	if err := checkIdentifier("ruleId", m.RuleID, false); err != nil {
		return err
	}
	return checkText("reason", m.Reason, MaxReasonBytes, false)
}

func (m Connection) wireBody() any { return m }

// Exchange is one row of the exchanges table: one
// HTTP exchange. Bodies are not stored. Status 0 means no response
// (the request was blocked, or the upstream gave none).
type Exchange struct {
	ID           uint64 `json:"id"`
	ConnectionID uint64 `json:"connectionId"`
	Ts           int64  `json:"ts"`
	Method       string `json:"method"`
	Host         string `json:"host"`
	Path         string `json:"path"`
	Status       int    `json:"status,omitempty"`
	BytesUp      uint64 `json:"bytesUp"`
	BytesDown    uint64 `json:"bytesDown"`
	DurationMs   uint64 `json:"durationMs,omitempty"`
	RuleID       string `json:"ruleId,omitempty"`
	Decision     string `json:"decision"`
	Reason       string `json:"reason,omitempty"`
	// CaptureKey is the proxy's own key of the exchange in capture records.
	// Zero means nothing was captured.
	CaptureKey uint64 `json:"captureKey,omitempty"`
}

// Type returns TypeExchange.
func (Exchange) Type() Type { return TypeExchange }

// Validate checks the record. A blocked exchange must say why.
func (m Exchange) Validate() error {
	if m.ID == 0 {
		return invalid("id", "zero")
	}
	if m.ConnectionID == 0 {
		return invalid("connectionId", "zero")
	}
	if err := checkCounts(count{"id", m.ID}, count{"connectionId", m.ConnectionID},
		count{"bytesUp", m.BytesUp}, count{"bytesDown", m.BytesDown}, count{"durationMs", m.DurationMs}, count{"captureKey", m.CaptureKey}); err != nil {
		return err
	}
	if err := checkTime("ts", m.Ts, true); err != nil {
		return err
	}
	if err := checkPattern("method", m.Method, MaxMethodBytes, methodRE, true); err != nil {
		return err
	}
	if err := checkHost("host", m.Host, true); err != nil {
		return err
	}
	if err := checkRequestPath("path", m.Path); err != nil {
		return err
	}
	if m.Status != 0 && (m.Status < 100 || m.Status > 599) {
		return invalid("status", "not an HTTP status from 100 to 599")
	}
	if err := checkIdentifier("ruleId", m.RuleID, false); err != nil {
		return err
	}
	if err := oneOf("decision", m.Decision, DecisionAllowed, DecisionBlocked); err != nil {
		return err
	}
	if m.Decision == DecisionBlocked && m.Reason == "" {
		return invalid("reason", "empty for a blocked exchange")
	}
	return checkText("reason", m.Reason, MaxReasonBytes, false)
}

func (m Exchange) wireBody() any { return m }

// DropCounter is one row of the drop_counters table: the
// total for one kind since the run started.
type DropCounter struct {
	Kind    string `json:"kind"`
	Packets uint64 `json:"packets"`
	FirstTs int64  `json:"firstTs,omitempty"`
	LastTs  int64  `json:"lastTs,omitempty"`
}

// ModelGatewayCeiling says that the model gateway refused a call because a ceiling of cost is reached.
type ModelGatewayCeiling struct {
	// Of is whose ceiling it is, in the words of the gateway, such as run or user. Empty: it did not say.
	Of string `json:"of,omitempty"`
}

// Type returns TypeModelGatewayCeiling.
func (ModelGatewayCeiling) Type() Type { return TypeModelGatewayCeiling }

// Validate checks the message.
func (m ModelGatewayCeiling) Validate() error { return checkIdentifier("of", m.Of, false) }

func (m ModelGatewayCeiling) wireBody() any { return m }

// ModelCallLimit says that the run asked for one more call to a model than its limit allows.
type ModelCallLimit struct {
	// Limit is the number of calls that passed.
	Limit int `json:"limit"`
}

// Type returns TypeModelCallLimit.
func (ModelCallLimit) Type() Type { return TypeModelCallLimit }

// Validate checks the message.
func (m ModelCallLimit) Validate() error {
	if m.Limit < 1 || m.Limit > MostModelCalls {
		return invalid("limit", "not a limit from 1 to 1000000")
	}
	return nil
}

func (m ModelCallLimit) wireBody() any { return m }

// CloneLoginGone says that no request gets the login of the run's own clone any
// more: it is wiped.
type CloneLoginGone struct {
	// Refused is why a rule of the clone was not taken, or empty when the clone
	// was over.
	Refused string `json:"refused,omitempty"`
}

// Type returns TypeCloneLoginGone.
func (CloneLoginGone) Type() Type { return TypeCloneLoginGone }

// Validate checks the record.
func (m CloneLoginGone) Validate() error {
	return checkText("refused", m.Refused, MaxReasonBytes, false)
}

func (m CloneLoginGone) wireBody() any { return m }

// DropCounters carries the run's drop counters, as totals.
type DropCounters struct {
	Counters []DropCounter `json:"counters"`
}

// Type returns TypeDropCounters.
func (DropCounters) Type() Type { return TypeDropCounters }

// Validate checks the record.
func (m DropCounters) Validate() error {
	if err := checkList("counters", len(m.Counters), MaxDropCounters); err != nil {
		return err
	}
	seen := map[string]bool{}
	for i, c := range m.Counters {
		f := "counters[" + strconv.Itoa(i) + "]"
		// Nothing else settles the list of drop kinds; the wire checks only
		// their form.
		if err := checkPattern(f+".kind", c.Kind, MaxDropKindBytes, dropKindRE, true); err != nil {
			return err
		}
		if seen[c.Kind] {
			return invalid(f+".kind", "duplicate kind")
		}
		seen[c.Kind] = true
		if err := checkCount(f+".packets", c.Packets); err != nil {
			return err
		}
		if err := checkTime(f+".firstTs", c.FirstTs, false); err != nil {
			return err
		}
		if err := checkTime(f+".lastTs", c.LastTs, false); err != nil {
			return err
		}
		if c.FirstTs != 0 && c.LastTs != 0 && c.LastTs < c.FirstTs {
			return invalid(f+".lastTs", "before firstTs")
		}
	}
	return nil
}

func (m DropCounters) wireBody() any {
	m.Counters = nonNil(m.Counters)
	return m
}

// Alert records a blocked misuse of a credential. It never
// carries the credential: Detail is a fixed sentence of the helper.
type Alert struct {
	Ts           int64  `json:"ts"`
	Kind         string `json:"kind"`
	Host         string `json:"host"`
	Slot         string `json:"slot,omitempty"`
	ConnectionID uint64 `json:"connectionId,omitempty"`
	ExchangeID   uint64 `json:"exchangeId,omitempty"`
	Detail       string `json:"detail"`
}

// Type returns TypeAlert.
func (Alert) Type() Type { return TypeAlert }

// Validate checks the record.
func (m Alert) Validate() error {
	if err := checkTime("ts", m.Ts, true); err != nil {
		return err
	}
	if err := oneOf("kind", m.Kind, AlertPlaceholderMisuse, AlertForeignCredential); err != nil {
		return err
	}
	if err := checkHost("host", m.Host, true); err != nil {
		return err
	}
	if err := checkIdentifier("slot", m.Slot, false); err != nil {
		return err
	}
	if err := checkCount("connectionId", m.ConnectionID); err != nil {
		return err
	}
	if err := checkCount("exchangeId", m.ExchangeID); err != nil {
		return err
	}
	return checkText("detail", m.Detail, MaxReasonBytes, true)
}

func (m Alert) wireBody() any { return m }

// CACertificate carries the run CA certificate from av-proxy to aviaryd. av-proxy makes the CA when it starts and
// sends this as its first record. The key never leaves av-proxy.
type CACertificate struct {
	// Certificate is the CA certificate as exactly one PEM block.
	Certificate string `json:"certificate"`
}

// Type returns TypeCACertificate.
func (CACertificate) Type() Type { return TypeCACertificate }

// Validate checks that Certificate is exactly one PEM CERTIFICATE block in
// its canonical form (no text before or after it, no PEM headers, standard
// line lengths), that it parses, and that it is a CA certificate for an
// ECDSA P-256 key. aviaryd checks the common name against its run.
func (m CACertificate) Validate() error {
	if m.Certificate == "" {
		return invalid("certificate", "empty")
	}
	if len(m.Certificate) > MaxCertificateBytes {
		return invalid("certificate", "longer than %d bytes", MaxCertificateBytes)
	}
	block, rest := pem.Decode([]byte(m.Certificate))
	if block == nil || block.Type != "CERTIFICATE" || len(rest) != 0 || len(block.Headers) != 0 ||
		string(pem.EncodeToMemory(block)) != m.Certificate {
		return invalid("certificate", "not exactly one PEM certificate")
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil || !cert.IsCA || !cert.BasicConstraintsValid {
		return invalid("certificate", "not a CA certificate")
	}
	key, ok := cert.PublicKey.(*ecdsa.PublicKey)
	if !ok || key.Curve != elliptic.P256() {
		return invalid("certificate", "not for an ECDSA P-256 key")
	}
	return nil
}

func (m CACertificate) wireBody() any { return m }
