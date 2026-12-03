package wire

import (
	"encoding/base64"
	"encoding/json"
	"reflect"
	"strconv"
	"unicode/utf8"
)

// Event kinds (trace contract, section 5).
const (
	EventKindSystem    = "system"
	EventKindUser      = "user"
	EventKindAssistant = "assistant"
	EventKindTool      = "tool"
	EventKindContext   = "context"
)

// Event origins: read from what the agent sent, or from the answer.
const (
	EventOriginRequest  = "request"
	EventOriginResponse = "response"
)

// Event statuses.
const (
	EventStatusOK      = "ok"
	EventStatusError   = "error"
	EventStatusRunning = "running"
)

// Capture parts.
const (
	CapturePartRequestHeaders  = "request-headers"
	CapturePartRequestBody     = "request-body"
	CapturePartResponseHeaders = "response-headers"
	CapturePartResponseBody    = "response-body"
)

// Attrs is the small object of an Event. A value is a string or a whole
// number from 0 to 2^63-1. The Go shape keeps them apart in two maps, so no
// interface{} holds an unchecked value. A key is in at most one map. On the
// wire both are one JSON object.
type Attrs struct {
	Strings map[string]string
	Ints    map[string]int64
}

// Len returns the number of entries.
func (a Attrs) Len() int { return len(a.Strings) + len(a.Ints) }

// object returns the JSON object form, or nil when there are no entries. The
// values are only strings and int64, checked by Validate.
func (a Attrs) object() map[string]any {
	if a.Len() == 0 {
		return nil
	}
	out := make(map[string]any, a.Len())
	for k, v := range a.Strings {
		out[k] = v
	}
	for k, v := range a.Ints {
		out[k] = v
	}
	return out
}

func (a Attrs) validate(field string) error {
	if err := checkList(field, a.Len(), MaxEventAttrs); err != nil {
		return err
	}
	for k, v := range a.Strings {
		if err := checkAttrKey(field, k); err != nil {
			return err
		}
		if _, dup := a.Ints[k]; dup {
			return invalid(field, "duplicate key")
		}
		if len(v) > MaxAttrValueBytes {
			return invalid(field, "a value is longer than %d bytes", MaxAttrValueBytes)
		}
		if !utf8.ValidString(v) {
			return invalid(field, "a value is not valid UTF-8")
		}
	}
	for k, v := range a.Ints {
		if err := checkAttrKey(field, k); err != nil {
			return err
		}
		if v < 0 {
			return invalid(field, "a number is negative")
		}
	}
	return nil
}

func checkAttrKey(field, k string) error {
	if k == "" || len(k) > MaxAttrKeyBytes || !attrKeyRE.MatchString(k) {
		return invalid(field, "a key is not 1 to %d characters of A-Z, a-z, 0-9 and _", MaxAttrKeyBytes)
	}
	return nil
}

// Event is one step of the model conversation, read by av-proxy from the
// traffic of a model API (trace contract, section 5). aviaryd adds the run,
// the source and the trust.
type Event struct {
	Ts        int64  `json:"ts"`
	Kind      string `json:"kind"`
	Origin    string `json:"origin"`
	Status    string `json:"status"`
	ToolUseID string `json:"toolUseId,omitempty"`
	// Summary is one line of at most MaxEventSummaryRunes characters. The
	// sender turns newlines into spaces; the wire refuses control characters.
	Summary string `json:"summary"`
	Attrs   Attrs  `json:"attrs,omitempty"`
	Text    string `json:"text,omitempty"`
	TextCut bool   `json:"textCut,omitempty"`
}

// Type returns TypeEvent.
func (Event) Type() Type { return TypeEvent }

// Validate checks the record.
func (m Event) Validate() error {
	if err := checkTime("ts", m.Ts, true); err != nil {
		return err
	}
	if err := oneOf("kind", m.Kind, EventKindSystem, EventKindUser, EventKindAssistant, EventKindTool, EventKindContext); err != nil {
		return err
	}
	if err := oneOf("origin", m.Origin, EventOriginRequest, EventOriginResponse); err != nil {
		return err
	}
	if err := oneOf("status", m.Status, EventStatusOK, EventStatusError, EventStatusRunning); err != nil {
		return err
	}
	if len(m.ToolUseID) > MaxToolUseIDBytes {
		return invalid("toolUseId", "longer than %d bytes", MaxToolUseIDBytes)
	}
	if !asciiPrintable(m.ToolUseID) {
		return invalid("toolUseId", "not printable ASCII")
	}
	if m.Summary == "" {
		return invalid("summary", "empty")
	}
	if !utf8.ValidString(m.Summary) {
		return invalid("summary", "not valid UTF-8")
	}
	if utf8.RuneCountInString(m.Summary) > MaxEventSummaryRunes {
		return invalid("summary", "longer than %d characters", MaxEventSummaryRunes)
	}
	if !printable(m.Summary) {
		return invalid("summary", "control character")
	}
	if err := m.Attrs.validate("attrs"); err != nil {
		return err
	}
	if len(m.Text) > MaxEventTextBytes {
		return invalid("text", "longer than %d bytes", MaxEventTextBytes)
	}
	if !utf8.ValidString(m.Text) {
		return invalid("text", "not valid UTF-8")
	}
	return nil
}

type eventWire struct {
	Ts        int64          `json:"ts"`
	Kind      string         `json:"kind"`
	Origin    string         `json:"origin"`
	Status    string         `json:"status"`
	ToolUseID string         `json:"toolUseId,omitempty"`
	Summary   string         `json:"summary"`
	Attrs     map[string]any `json:"attrs,omitempty"`
	Text      string         `json:"text,omitempty"`
	TextCut   bool           `json:"textCut,omitempty"`
}

func (m Event) wireBody() any {
	return eventWire{m.Ts, m.Kind, m.Origin, m.Status, m.ToolUseID, m.Summary, m.Attrs.object(), m.Text, m.TextCut}
}

// Capture is one chunk of a captured part of an HTTP exchange (ruling E25).
// The bytes are inert: aviaryd joins, hashes and stores them, never parses
// them. Exchange is the proxy's own key, which the exchange record names in
// captureKey.
type Capture struct {
	Exchange uint64 `json:"exchange"`
	Part     string `json:"part"`
	Seq      int    `json:"seq"`
	// Data is standard base64 on the wire, at most MaxCaptureChunkBytes
	// decoded. It may be empty only when Last is true.
	Data []byte `json:"data"`
	Last bool   `json:"last"`
	// Cut says the part was longer than the sender kept.
	Cut bool `json:"cut"`
}

// Type returns TypeCapture.
func (Capture) Type() Type { return TypeCapture }

// Validate checks the record.
func (m Capture) Validate() error {
	if m.Exchange == 0 {
		return invalid("exchange", "zero")
	}
	if err := checkCount("exchange", m.Exchange); err != nil {
		return err
	}
	if err := oneOf("part", m.Part, CapturePartRequestHeaders, CapturePartRequestBody, CapturePartResponseHeaders, CapturePartResponseBody); err != nil {
		return err
	}
	if m.Seq < 0 || m.Seq > MaxCaptureSeq {
		return invalid("seq", "not from 0 to %d", MaxCaptureSeq)
	}
	if len(m.Data) > MaxCaptureChunkBytes {
		return invalid("data", "longer than %d bytes", MaxCaptureChunkBytes)
	}
	if len(m.Data) == 0 && !m.Last {
		return invalid("data", "empty and not the last chunk")
	}
	return nil
}

type captureWire struct {
	Exchange uint64 `json:"exchange"`
	Part     string `json:"part"`
	Seq      int    `json:"seq"`
	Data     []byte `json:"data"`
	Last     bool   `json:"last"`
	Cut      bool   `json:"cut"`
}

func (m Capture) wireBody() any {
	if m.Data == nil {
		m.Data = []byte{} // a nil slice would marshal as null
	}
	return captureWire(m)
}

var (
	attrsType = reflect.TypeOf(Attrs{})
	bytesType = reflect.TypeOf([]byte(nil))
)

// walkAttrs reads the attrs object after its opening token. It refuses a
// duplicate key, a bad key, more than MaxEventAttrs entries, and any value
// that is not a string or a whole number from 0 to 2^63-1 (null, boolean,
// object, array, fraction, exponent and negative number are refused).
func walkAttrs(dec *json.Decoder, open json.Token, v reflect.Value, path string) error {
	if d, ok := open.(json.Delim); !ok || d != '{' {
		return schemaError(path, "want an object")
	}
	var a Attrs
	seen := map[string]bool{}
	for dec.More() {
		kt, err := dec.Token()
		if err != nil {
			return schemaError("", "invalid JSON")
		}
		key, ok := kt.(string)
		if !ok {
			return schemaError("", "invalid JSON")
		}
		if len(seen) >= MaxEventAttrs {
			return schemaError(path, "more than %d entries", MaxEventAttrs)
		}
		if seen[key] {
			return schemaError(path, "duplicate key")
		}
		seen[key] = true
		if key == "" || len(key) > MaxAttrKeyBytes || !attrKeyRE.MatchString(key) {
			return schemaError(path, "a key is not in the allowed form")
		}
		vt, err := dec.Token()
		if err != nil {
			return schemaError("", "invalid JSON")
		}
		switch x := vt.(type) {
		case string:
			if len(x) > MaxAttrValueBytes {
				return schemaError(path, "a value is longer than %d bytes", MaxAttrValueBytes)
			}
			if a.Strings == nil {
				a.Strings = map[string]string{}
			}
			a.Strings[key] = x
		case json.Number:
			s := string(x)
			n, err := strconv.ParseInt(s, 10, 64)
			if err != nil || n < 0 || s[0] == '-' {
				return schemaError(path, "a number is not a whole number from 0 to 2^63-1")
			}
			if a.Ints == nil {
				a.Ints = map[string]int64{}
			}
			a.Ints[key] = n
		default:
			return schemaError(path, "a value is not a string or a whole number")
		}
	}
	if _, err := dec.Token(); err != nil {
		return schemaError("", "invalid JSON")
	}
	v.Set(reflect.ValueOf(a))
	return nil
}

// walkBytes reads a []byte field written as canonical standard base64: with
// padding, no line breaks, no stray bits. It refuses an encoded form longer
// than a full chunk before it decodes.
func walkBytes(tok json.Token, v reflect.Value, path string) error {
	s, ok := tok.(string)
	if !ok {
		return schemaError(path, "want a base64 string")
	}
	if len(s) > base64.StdEncoding.EncodedLen(MaxCaptureChunkBytes) {
		return schemaError(path, "longer than %d bytes decoded", MaxCaptureChunkBytes)
	}
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	// The decoder skips CR and LF; a canonical form has none.
	if err != nil || base64.StdEncoding.EncodedLen(len(b)) != len(s) {
		return schemaError(path, "not canonical standard base64")
	}
	v.SetBytes(b)
	return nil
}
