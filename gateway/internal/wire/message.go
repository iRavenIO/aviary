package wire

import (
	"encoding/json"
	"errors"
	"fmt"
)

// Version is the only envelope version this package reads or writes.
const Version = 1

// Type names a message.
type Type string

// Control messages, from aviaryd to a helper.
const (
	// TypeStart starts a helper with the mode, the allowed names and the
	// policy. av-netstack and av-proxy each get one.
	TypeStart Type = "start"
	// TypeInjectorConfig carries the run's credentials and allowPrivate
	// ranges to av-injector.
	TypeInjectorConfig Type = "injector-config"
	// TypeAllowRule pushes one rule added during the run.
	TypeAllowRule Type = "allow-rule"
	// TypeRemoveRule takes back a rule that allow-rule added during the run.
	TypeRemoveRule Type = "remove-rule"
	// TypeSetMode switches the network mode of the run.
	TypeSetMode Type = "set-mode"
	// TypeSetRules puts all rules of a live run in the place of the old ones (pod only), and TypeRulesSet answers it.
	TypeSetRules Type = "set-rules"
	TypeRulesSet Type = "rules-set"
	// TypeSetCredential replaces the secret of one credential slot of
	// av-injector during the run.
	TypeSetCredential Type = "set-credential"
	// TypeKeyAnswer answers a key question of av-injector.
	TypeKeyAnswer Type = "key-answer"
	// TypeStop asks the helper to finish and exit.
	TypeStop Type = "stop"
)

// Record messages, from a helper to aviaryd.
const (
	// TypeConnection fills one row of the connections table.
	TypeConnection Type = "connection"
	// TypeSSHStream tells aviaryd that an SSH stream opened or ended. Only av-proxy sends it.
	TypeSSHStream Type = "ssh-stream"
	// TypeSSHSession gives aviaryd the server's key exchange proof of an
	// announced SSH stream.
	TypeSSHSession Type = "ssh-session"
	// TypeExchange fills one row of the exchanges table.
	TypeExchange Type = "exchange"
	// TypeDropCounters carries the run's drop counters, as totals.
	TypeDropCounters Type = "drop-counters"
	// TypeCloneLoginGone says that av-injector has wiped the login of the run's
	// own clone. Only a keeper on a cluster gives it one.
	TypeCloneLoginGone Type = "clone-login-gone"
	// TypeMakeSealingKey asks av-injector for the key that secrets of the run
	// are sealed to, and TypeSealingKey is the answer (ADR 0022).
	TypeMakeSealingKey Type = "make-sealing-key"
	TypeSealingKey     Type = "sealing-key"
	// TypeLineConfig tells av-line whose Mac it may speak with. It answers with TypeLineKey, and then tells in
	// TypeLineState whether the line stands (ADR 0025).
	TypeLineConfig Type = "line-config"
	TypeLineKey    Type = "line-key"
	TypeLineState  Type = "line-state"
	// TypeSealedSecret hands av-injector a sealed value, and TypeSecretOpened
	// says whether it opened.
	TypeSealedSecret Type = "sealed-secret"
	TypeSecretOpened Type = "secret-opened"
	// TypeModelCallLimit says that av-proxy refused a call to a model because the run had made all that its limit
	// allows. It is sent once, by av-proxy.
	TypeModelCallLimit Type = "model-call-limit"
	// TypeModelGatewayCeiling says that the model gateway refused a call because a ceiling of cost is reached. Once in a run.
	TypeModelGatewayCeiling Type = "model-gateway-ceiling"
	// TypeKeyQuestion asks whether a key of the person may go into a request.
	// Only av-injector sends it.
	TypeKeyQuestion Type = "key-question"
	// TypeKeyUse says that a key of the person went to a host. Only
	// av-injector sends it.
	TypeKeyUse Type = "key-use"
	// TypeAlert records a blocked misuse of a credential.
	TypeAlert Type = "alert"
	// TypeCACertificate carries the run CA certificate that av-proxy made. It is the first record on av-proxy's
	// record descriptor.
	TypeCACertificate Type = "ca-certificate"
	// TypeEvent carries one step of the model conversation, decoded by
	// av-proxy.
	TypeEvent Type = "event"
	// TypeCapture carries one chunk of a captured request or answer part.
	TypeCapture Type = "capture"
)

// Channel is the direction a message type belongs to. A decoder for one
// channel refuses the types of the other, so a helper cannot send a
// control message to aviaryd.
type Channel int

const (
	// ControlChannel carries messages from aviaryd to a helper.
	ControlChannel Channel = iota + 1
	// RecordChannel carries messages from a helper to aviaryd.
	RecordChannel
)

// Message is one of the message types of this package.
type Message interface {
	// Type returns the message type.
	Type() Type
	// Validate checks every field against its limits and its form.
	Validate() error
	// wireBody returns the value to marshal as the body. Types that hold a
	// Secret return a private form that carries the value itself.
	wireBody() any
}

// ErrUnknownType is returned for a type this package does not know.
var ErrUnknownType = errors.New("wire: unknown message type")

// ErrWrongChannel is returned for a known type sent on the other channel.
var ErrWrongChannel = errors.New("wire: message type not allowed on this channel")

type envelope struct {
	Version int             `json:"version"`
	Type    Type            `json:"type"`
	Body    json.RawMessage `json:"body"`
}

type entry struct {
	channel Channel
	decode  func(body []byte) (Message, error)
}

var registry = map[Type]entry{
	TypeStart:          {ControlChannel, decodePlain[Start]},
	TypeInjectorConfig: {ControlChannel, decodeInjectorConfig},
	TypeAllowRule:      {ControlChannel, decodePlain[AllowRule]},
	TypeRemoveRule:     {ControlChannel, decodePlain[RemoveRule]},
	TypeSetMode:        {ControlChannel, decodePlain[SetMode]},
	TypeSetRules:       {ControlChannel, decodePlain[SetRules]},
	TypeRulesSet:       {RecordChannel, decodePlain[RulesSet]},
	TypeSetCredential:  {ControlChannel, decodeSetCredential},
	TypeKeyAnswer:      {ControlChannel, decodePlain[KeyAnswer]},
	TypeMakeSealingKey: {ControlChannel, decodePlain[MakeSealingKey]},
	TypeSealedSecret:   {ControlChannel, decodePlain[SealedSecret]},
	TypeSealingKey:     {RecordChannel, decodePlain[SealingKey]},
	TypeLineConfig:     {ControlChannel, decodePlain[LineConfig]},
	TypeLineKey:        {RecordChannel, decodePlain[LineKey]},
	TypeLineState:      {RecordChannel, decodePlain[LineState]},
	TypeSecretOpened:   {RecordChannel, decodePlain[SecretOpened]},
	TypeKeyQuestion:    {RecordChannel, decodePlain[KeyQuestion]},
	TypeKeyUse:         {RecordChannel, decodePlain[KeyUse]},
	TypeStop:           {ControlChannel, decodePlain[Stop]},
	TypeBlockRanges:    {ControlChannel, decodePlain[BlockRanges]},
	// Agent browser frames.
	TypeSetBrowserSecret:    {ControlChannel, decodeSetBrowserSecret},
	TypeBrowserCookies:      {ControlChannel, decodeBrowserCookies},
	TypeClearBrowserScope:   {ControlChannel, decodeClearBrowserScope},
	TypeBrowserCookieSeen:   {RecordChannel, decodeBrowserCookieSeen},
	TypeConnection:          {RecordChannel, decodePlain[Connection]},
	TypeSSHStream:           {RecordChannel, decodePlain[SSHStream]},
	TypeSSHSession:          {RecordChannel, decodePlain[SSHSession]},
	TypeExchange:            {RecordChannel, decodePlain[Exchange]},
	TypeDropCounters:        {RecordChannel, decodePlain[DropCounters]},
	TypeCloneLoginGone:      {RecordChannel, decodePlain[CloneLoginGone]},
	TypeModelCallLimit:      {RecordChannel, decodePlain[ModelCallLimit]},
	TypeModelGatewayCeiling: {RecordChannel, decodePlain[ModelGatewayCeiling]},
	TypeAlert:               {RecordChannel, decodePlain[Alert]},
	TypeCACertificate:       {RecordChannel, decodePlain[CACertificate]},
	TypeEvent:               {RecordChannel, decodePlain[Event]},
	TypeCapture:             {RecordChannel, decodePlain[Capture]},
}

// ChannelOf returns the channel of a message type, or 0 for an unknown type.
func ChannelOf(t Type) Channel { return registry[t].channel }

// decodePlain decodes a type whose struct is its own wire form. Decode
// returns every message as a value, never a pointer.
func decodePlain[T Message](body []byte) (Message, error) {
	var m T
	if err := decodeStrict(body, &m); err != nil {
		return nil, err
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

// Encode validates m and returns the frame payload. The payload of a message
// that holds a Secret contains the secret: write it with WriteMessage, which
// wipes it, or wipe it yourself.
func Encode(m Message) ([]byte, error) {
	if m == nil {
		return nil, fmt.Errorf("wire: encode: nil message")
	}
	if _, ok := registry[m.Type()]; !ok {
		return nil, ErrUnknownType
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	body, err := json.Marshal(m.wireBody())
	if err != nil {
		return nil, fmt.Errorf("wire: encode %s: marshal failed", m.Type())
	}
	payload, err := json.Marshal(envelope{Version: Version, Type: m.Type(), Body: body})
	wipe(body)
	if err != nil {
		return nil, fmt.Errorf("wire: encode %s: marshal failed", m.Type())
	}
	if len(payload) > MaxFrameBytes {
		wipe(payload)
		return nil, ErrFrameTooLarge
	}
	return payload, nil
}

// WriteMessage encodes m, writes it as one frame and wipes the encoded bytes.
func WriteMessage(w *Writer, m Message) error {
	payload, err := Encode(m)
	if err != nil {
		return err
	}
	defer wipe(payload)
	return w.WriteFrame(payload)
}

// Decode decodes one frame payload read from channel ch. It refuses a type
// of the other channel.
func Decode(ch Channel, payload []byte) (Message, error) {
	if len(payload) == 0 {
		return nil, ErrEmptyFrame
	}
	if len(payload) > MaxFrameBytes {
		return nil, ErrFrameTooLarge
	}
	var env envelope
	if err := decodeStrict(payload, &env); err != nil {
		return nil, err
	}
	if env.Version != Version {
		return nil, invalid("version", "not %d", Version)
	}
	e, ok := registry[env.Type]
	if !ok {
		return nil, ErrUnknownType
	}
	if e.channel != ch {
		return nil, ErrWrongChannel
	}
	m, err := e.decode(env.Body)
	wipe(env.Body)
	return m, err
}

// DecodeControl decodes a payload read on a control channel (in a helper).
func DecodeControl(payload []byte) (Message, error) { return Decode(ControlChannel, payload) }

// DecodeRecord decodes a payload read on a record channel (in aviaryd).
func DecodeRecord(payload []byte) (Message, error) { return Decode(RecordChannel, payload) }

// ReadMessage reads one frame from r and decodes it for channel ch.
func ReadMessage(r *Reader, ch Channel) (Message, error) {
	payload, err := r.ReadFrame()
	if err != nil {
		return nil, err
	}
	m, err := Decode(ch, payload)
	wipe(payload)
	return m, err
}
