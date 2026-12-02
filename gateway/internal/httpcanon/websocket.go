package httpcanon

import (
	"crypto/sha1" //nolint:gosec // RFC 6455 fixes SHA-1 for the accept value; it is not used for security here.
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"slices"
	"strings"
)

// webSocketGUID is fixed by RFC 6455, 1.3.
const webSocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

// webSocketKeyBytes is the decoded length of Sec-WebSocket-Key (RFC 6455,
// 4.1).
const webSocketKeyBytes = 16

// webSocketMaxControlPayload is fixed by RFC 6455, 5.5.
const webSocketMaxControlPayload = 125

// webSocketOfferFields are the handshake fields the writer sets itself.
var webSocketOfferFields = []string{
	"sec-websocket-key",
	"sec-websocket-version",
	"sec-websocket-protocol",
	"sec-websocket-extensions",
}

// WebSocketCoverage says what this package checks on a WebSocket
// connection and what it does not. av-proxy puts it in the record so a
// reader knows how far the relay can be trusted.
type WebSocketCoverage struct {
	Checked    []string
	NotChecked []string
}

// WebSocketScope is the coverage of this package.
var WebSocketScope = WebSocketCoverage{
	Checked: []string{
		"request: GET, HTTP/1.1, no body, one Upgrade: websocket, Connection names upgrade",
		"request: one Sec-WebSocket-Key of 16 bytes in base64, one Sec-WebSocket-Version: 13",
		"request: Sec-WebSocket-Extensions removed, so no extension (and no compression) is agreed",
		"answer: 101 only to a WebSocket request, Upgrade: websocket, Connection names upgrade",
		"answer: Sec-WebSocket-Accept matches the key, no extension, subprotocol one of those offered",
		"frames: reserved bits zero, known opcode, guest frames masked, server frames not masked",
		"frames: minimal length encoding, payload at most WebSocketMaxFramePayload",
		"frames: control frames final and at most 125 bytes, close payload not 1 byte",
		"frames: continuation only inside a fragmented message, no new message inside one",
	},
	NotChecked: []string{
		"WebSocket over HTTP/2 (extended CONNECT): refused, not relayed",
		"UTF-8 validity of text messages",
		"close status codes",
		"the content of messages, and the total size of a fragmented message",
		"Origin and cookies, which pass to the server unchanged",
	},
}

// WebSocketOffer is a checked WebSocket upgrade request.
type WebSocketOffer struct {
	Key       string
	Version   string
	Protocols []string
}

// WebSocketAnswer is a checked 101 answer.
type WebSocketAnswer struct {
	Accept   string
	Protocol string
}

func acceptFor(key string) string {
	sum := sha1.Sum([]byte(key + webSocketGUID)) //nolint:gosec // see the import.
	return base64.StdEncoding.EncodeToString(sum[:])
}

// setUpgrade checks Upgrade and Connection: upgrade. Only WebSocket may
// upgrade (survey G9); h2c and every other protocol are refused.
func (r *Request) setUpgrade(h Header) error {
	up := h.Values("upgrade")
	connUpgrade := hasToken(h.Values("connection"), "upgrade")
	if len(up) == 0 && !connUpgrade {
		return nil
	}
	if len(up) != 1 || !strings.EqualFold(strings.Trim(up[0], " \t"), "websocket") {
		return refuse(ReasonBadUpgrade, "")
	}
	if !connUpgrade {
		return refuse(ReasonBadWebSocket, "Connection does not name upgrade")
	}
	if r.Method != "GET" {
		return refuse(ReasonBadWebSocket, "method is not GET")
	}
	if r.BodyDeclared {
		return refuse(ReasonBadWebSocket, "request has a body")
	}
	keys := h.Values("sec-websocket-key")
	if len(keys) != 1 {
		return refuse(ReasonBadWebSocket, "Sec-WebSocket-Key")
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(keys[0])
	if err != nil || len(raw) != webSocketKeyBytes {
		return refuse(ReasonBadWebSocket, "Sec-WebSocket-Key")
	}
	versions := h.Values("sec-websocket-version")
	if len(versions) != 1 || versions[0] != "13" {
		return refuse(ReasonBadWebSocket, "Sec-WebSocket-Version")
	}
	var protocols []string
	for _, v := range h.Values("sec-websocket-protocol") {
		for _, p := range strings.Split(v, ",") {
			p = strings.Trim(p, " \t")
			if !isToken(p) {
				return refuse(ReasonBadWebSocket, "Sec-WebSocket-Protocol")
			}
			protocols = append(protocols, p)
		}
	}
	r.WebSocket = &WebSocketOffer{Key: keys[0], Version: "13", Protocols: protocols}
	return nil
}

// checkWebSocketAnswer checks a 101 answer against the offer.
func checkWebSocketAnswer(offer *WebSocketOffer, h Header) (*WebSocketAnswer, error) {
	bad := func(d string) error {
		return &Error{Reason: ReasonBadWebSocketAnswer, Detail: d, Upstream: true}
	}
	up := h.Values("upgrade")
	if len(up) != 1 || !strings.EqualFold(up[0], "websocket") {
		return nil, bad("Upgrade")
	}
	if !hasToken(h.Values("connection"), "upgrade") {
		return nil, bad("Connection")
	}
	acc := h.Values("sec-websocket-accept")
	if len(acc) != 1 || acc[0] != acceptFor(offer.Key) {
		return nil, bad("Sec-WebSocket-Accept")
	}
	if len(h.Values("sec-websocket-extensions")) > 0 {
		return nil, bad("extension not offered")
	}
	ans := &WebSocketAnswer{Accept: acc[0]}
	protos := h.Values("sec-websocket-protocol")
	switch {
	case len(protos) > 1:
		return nil, bad("Sec-WebSocket-Protocol")
	case len(protos) == 1:
		found := false
		for _, p := range offer.Protocols {
			if p == protos[0] {
				found = true
			}
		}
		if !found {
			return nil, bad("subprotocol not offered")
		}
		ans.Protocol = protos[0]
	}
	return ans, nil
}

// Opcode is a WebSocket frame opcode.
type Opcode byte

// Opcodes of RFC 6455, 5.2.
const (
	OpContinuation Opcode = 0x0
	OpText         Opcode = 0x1
	OpBinary       Opcode = 0x2
	OpClose        Opcode = 0x8
	OpPing         Opcode = 0x9
	OpPong         Opcode = 0xA
)

func (o Opcode) control() bool { return o >= OpClose }

// Frame is one WebSocket frame. Payload is unmasked.
type Frame struct {
	Fin     bool
	Opcode  Opcode
	Masked  bool
	MaskKey [4]byte
	Payload []byte
}

func frameError(d string) error {
	return &Error{Reason: ReasonBadWebSocketFrame, Detail: d}
}

// ReadFrame reads one frame. fromGuest selects the masking rule: frames
// from the guest must be masked, frames from the server must not be. The
// payload is read only after its length is checked against maxPayload.
// A refusal from the server side has Upstream set by the caller's choice
// of fromGuest.
func ReadFrame(r io.Reader, fromGuest bool, maxPayload int64) (*Frame, error) {
	f, err := readFrame(r, fromGuest, maxPayload)
	if err != nil && !fromGuest {
		return nil, upstream(err)
	}
	return f, err
}

func readFrame(r io.Reader, fromGuest bool, maxPayload int64) (*Frame, error) {
	var hdr [2]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		if errors.Is(err, io.EOF) {
			return nil, io.EOF
		}
		return nil, refuse(ReasonTruncated, "inside a frame header")
	}
	f := &Frame{Fin: hdr[0]&0x80 != 0, Opcode: Opcode(hdr[0] & 0x0f), Masked: hdr[1]&0x80 != 0}
	if hdr[0]&0x70 != 0 {
		return nil, frameError("reserved bit set")
	}
	switch f.Opcode {
	case OpContinuation, OpText, OpBinary, OpClose, OpPing, OpPong:
	default:
		return nil, frameError("unknown opcode")
	}
	if f.Masked != fromGuest {
		return nil, frameError("wrong masking")
	}
	length := uint64(hdr[1] & 0x7f)
	switch length {
	case 126:
		var b [2]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return nil, refuse(ReasonTruncated, "inside a frame header")
		}
		length = uint64(binary.BigEndian.Uint16(b[:]))
		if length < 126 {
			return nil, frameError("length not in minimal form")
		}
	case 127:
		var b [8]byte
		if _, err := io.ReadFull(r, b[:]); err != nil {
			return nil, refuse(ReasonTruncated, "inside a frame header")
		}
		length = binary.BigEndian.Uint64(b[:])
		if length>>63 != 0 {
			return nil, frameError("length high bit set")
		}
		if length <= 0xffff {
			return nil, frameError("length not in minimal form")
		}
	}
	if f.Opcode.control() {
		if !f.Fin {
			return nil, frameError("fragmented control frame")
		}
		if length > webSocketMaxControlPayload {
			return nil, frameError("control frame too long")
		}
		if f.Opcode == OpClose && length == 1 {
			return nil, frameError("close payload of 1 byte")
		}
	}
	if length > uint64(maxPayload) {
		return nil, &Error{Reason: ReasonWebSocketFrameLarge}
	}
	if f.Masked {
		if _, err := io.ReadFull(r, f.MaskKey[:]); err != nil {
			return nil, refuse(ReasonTruncated, "inside a frame header")
		}
	}
	payload, err := readPayload(r, int(length))
	if err != nil {
		return nil, err
	}
	f.Payload = payload
	if f.Masked {
		mask(f.Payload, f.MaskKey)
	}
	return f, nil
}

// readPayload reads exactly n bytes in steps of at most
// WebSocketReadChunkBytes. The buffer grows only after the bytes before it
// have arrived, so a header that announces n bytes and then stops costs one
// step, not n.
func readPayload(r io.Reader, n int) ([]byte, error) {
	b := make([]byte, 0, min(n, WebSocketReadChunkBytes))
	for len(b) < n {
		step := min(n-len(b), WebSocketReadChunkBytes)
		b = slices.Grow(b, step)
		if _, err := io.ReadFull(r, b[len(b):len(b)+step]); err != nil {
			return nil, refuse(ReasonTruncated, "inside a frame payload")
		}
		b = b[:len(b)+step]
	}
	return b, nil
}

func mask(b []byte, key [4]byte) {
	for i := range b {
		b[i] ^= key[i%4]
	}
}

// WriteFrame writes a frame in minimal form, masked with its MaskKey when
// Masked is set.
func WriteFrame(w io.Writer, f *Frame) error {
	b := make([]byte, 0, 14+len(f.Payload))
	first := byte(f.Opcode) & 0x0f
	if f.Fin {
		first |= 0x80
	}
	var m byte
	if f.Masked {
		m = 0x80
	}
	n := len(f.Payload)
	switch {
	case n < 126:
		b = append(b, first, m|byte(n))
	case n <= 0xffff:
		b = append(b, first, m|126)
		b = binary.BigEndian.AppendUint16(b, uint16(n))
	default:
		b = append(b, first, m|127)
		b = binary.BigEndian.AppendUint64(b, uint64(n))
	}
	start := len(b)
	if f.Masked {
		b = append(b, f.MaskKey[:]...)
		start = len(b)
	}
	b = append(b, f.Payload...)
	if f.Masked {
		mask(b[start:], f.MaskKey)
	}
	_, err := w.Write(b)
	return err
}

// RelayFrames reads frames from src, checks them and the message sequence,
// passes each to observe (which may be nil) and writes it to dst. It
// returns nil after it relays a close frame and io.EOF when src ends
// between frames. A refusal stops the relay; the caller closes both sides.
func RelayFrames(dst io.Writer, src io.Reader, fromGuest bool, maxPayload int64, observe func(*Frame)) error {
	inMessage := false
	for {
		f, err := ReadFrame(src, fromGuest, maxPayload)
		if err != nil {
			return err
		}
		if !f.Opcode.control() {
			switch {
			case f.Opcode == OpContinuation && !inMessage:
				return sideError(frameError("continuation outside a message"), fromGuest)
			case f.Opcode != OpContinuation && inMessage:
				return sideError(frameError("new message inside a fragmented one"), fromGuest)
			}
			inMessage = !f.Fin
		}
		if observe != nil {
			observe(f)
		}
		if err := WriteFrame(dst, f); err != nil {
			return err
		}
		if fl, ok := dst.(interface{ Flush() error }); ok {
			if err := fl.Flush(); err != nil {
				return err
			}
		}
		if f.Opcode == OpClose {
			return nil
		}
	}
}

func sideError(err error, fromGuest bool) error {
	if fromGuest {
		return err
	}
	return upstream(err)
}
