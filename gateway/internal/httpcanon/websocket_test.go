package httpcanon

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"strings"
	"testing"
)

const wsKey = "dGhlIHNhbXBsZSBub25jZQ=="

// wsAccept is the example answer of RFC 6455, 1.3.
const wsAccept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="

func wsRequest(t *testing.T) *Request {
	t.Helper()
	return mustRead(t, "GET /chat HTTP/1.1\r\n"+host+
		"Upgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n"+
		"Sec-WebSocket-Key: "+wsKey+"\r\nSec-WebSocket-Version: 13\r\n"+
		"Sec-WebSocket-Protocol: chat, superchat\r\n"+
		"Sec-WebSocket-Extensions: permessage-deflate\r\nOrigin: https://app.example.com\r\n\r\n", tlsConn)
}

func TestWebSocketHandshake(t *testing.T) {
	r := wsRequest(t)
	if r.WebSocket == nil || r.WebSocket.Key != wsKey || len(r.WebSocket.Protocols) != 2 {
		t.Fatalf("offer %+v", r.WebSocket)
	}
	if !r.Policy().WebSocket {
		t.Fatal("policy request not marked WebSocket")
	}
	var out bytes.Buffer
	if err := WriteRequest(&out, r); err != nil {
		t.Fatal(err)
	}
	want := "GET /chat HTTP/1.1\r\nhost: api.example.com\r\nconnection: upgrade\r\nupgrade: websocket\r\n" +
		"sec-websocket-key: " + wsKey + "\r\nsec-websocket-version: 13\r\nsec-websocket-protocol: chat, superchat\r\n" +
		"origin: https://app.example.com\r\n\r\n"
	if out.String() != want {
		t.Fatalf("wrote %q", out.String())
	}

	ok := "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + wsAccept + "\r\n"
	resp, err := ReadResponse(reader(ok+"Sec-WebSocket-Protocol: chat\r\n\r\n"), r)
	if err != nil || resp.WebSocket == nil || resp.WebSocket.Protocol != "chat" {
		t.Fatalf("answer: %v %+v", err, resp)
	}
	out.Reset()
	if err := WriteResponse(&out, resp); err != nil {
		t.Fatal(err)
	}
	if out.String() != "HTTP/1.1 101 Switching Protocols\r\nconnection: upgrade\r\nupgrade: websocket\r\n"+
		"sec-websocket-accept: "+wsAccept+"\r\nsec-websocket-protocol: chat\r\n\r\n" {
		t.Fatalf("answer wrote %q", out.String())
	}

	bad := []struct {
		name, raw string
	}{
		{"wrong accept", strings.Replace(ok, wsAccept, "AAAA"+wsAccept[4:], 1) + "\r\n"},
		{"extension", ok + "Sec-WebSocket-Extensions: permessage-deflate\r\n\r\n"},
		{"protocol not offered", ok + "Sec-WebSocket-Protocol: other\r\n\r\n"},
		{"two protocols", ok + "Sec-WebSocket-Protocol: chat\r\nSec-WebSocket-Protocol: superchat\r\n\r\n"},
		{"no upgrade", strings.Replace(ok, "Upgrade: websocket\r\n", "", 1) + "\r\n"},
		{"no connection", strings.Replace(ok, "Connection: Upgrade\r\n", "", 1) + "\r\n"},
	}
	for _, tc := range bad {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ReadResponse(reader(tc.raw), r)
			wantReason(t, err, ReasonBadWebSocketAnswer)
		})
	}
}

func frameBytes(t *testing.T, f *Frame) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := WriteFrame(&b, f); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func TestFrameRoundTrip(t *testing.T) {
	for _, n := range []int{0, 125, 126, 0xffff, 0x10000} {
		f := &Frame{Fin: true, Opcode: OpBinary, Masked: true, MaskKey: [4]byte{1, 2, 3, 4}, Payload: bytes.Repeat([]byte{'x'}, n)}
		got, err := ReadFrame(bytes.NewReader(frameBytes(t, f)), true, WebSocketMaxFramePayload)
		if err != nil || !bytes.Equal(got.Payload, f.Payload) || got.MaskKey != f.MaskKey {
			t.Fatalf("n=%d: %v", n, err)
		}
	}
}

func TestFrameRefusals(t *testing.T) {
	masked := func(first, second byte, rest ...byte) []byte {
		return append([]byte{first, second | 0x80}, rest...)
	}
	len126 := binary.BigEndian.AppendUint16(nil, 10)
	len127 := binary.BigEndian.AppendUint64(nil, 100)
	high := binary.BigEndian.AppendUint64(nil, 1<<63)
	huge := binary.BigEndian.AppendUint64(nil, 1<<40)
	cases := []struct {
		name      string
		raw       []byte
		fromGuest bool
		want      Reason
	}{
		{"reserved bit", masked(0xC1, 0), true, ReasonBadWebSocketFrame},
		{"unknown opcode", masked(0x83, 0), true, ReasonBadWebSocketFrame},
		{"guest unmasked", []byte{0x81, 0x00}, true, ReasonBadWebSocketFrame},
		{"server masked", []byte{0x81, 0x80, 0, 0, 0, 0}, false, ReasonBadWebSocketFrame},
		{"non-minimal 16", masked(0x82, 126, len126...), true, ReasonBadWebSocketFrame},
		{"non-minimal 64", masked(0x82, 127, len127...), true, ReasonBadWebSocketFrame},
		{"high bit", masked(0x82, 127, high...), true, ReasonBadWebSocketFrame},
		{"over limit", masked(0x82, 127, huge...), true, ReasonWebSocketFrameLarge},
		{"over limit from server", append([]byte{0x82, 127}, huge...), false, ReasonWebSocketFrameLarge},
		{"fragmented ping", masked(0x09, 0), true, ReasonBadWebSocketFrame},
		{"long ping", masked(0x89, 126, binary.BigEndian.AppendUint16(nil, 200)...), true, ReasonBadWebSocketFrame},
		{"close of 1 byte", masked(0x88, 1, 0, 0, 0, 0, 'x'), true, ReasonBadWebSocketFrame},
		{"truncated payload", masked(0x81, 5, 0, 0, 0, 0, 'a'), true, ReasonTruncated},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ReadFrame(bytes.NewReader(tc.raw), tc.fromGuest, WebSocketMaxFramePayload)
			wantReason(t, err, tc.want)
			if e := err.(*Error); e.Upstream == tc.fromGuest {
				t.Fatalf("upstream mark %v for fromGuest %v", e.Upstream, tc.fromGuest)
			}
		})
	}
}

func TestRelayFrames(t *testing.T) {
	key := [4]byte{9, 8, 7, 6}
	var src bytes.Buffer
	for _, f := range []*Frame{
		{Fin: false, Opcode: OpText, Masked: true, MaskKey: key, Payload: []byte("hel")},
		{Fin: true, Opcode: OpPing, Masked: true, MaskKey: key, Payload: []byte("p")},
		{Fin: true, Opcode: OpContinuation, Masked: true, MaskKey: key, Payload: []byte("lo")},
		{Fin: true, Opcode: OpClose, Masked: true, MaskKey: key, Payload: []byte{3, 232}},
		{Fin: true, Opcode: OpText, Masked: true, MaskKey: key, Payload: []byte("after close")},
	} {
		src.Write(frameBytes(t, f))
	}
	want := src.Bytes()[:src.Len()-len(frameBytes(t, &Frame{Fin: true, Opcode: OpText, Masked: true, Payload: []byte("after close")}))]

	a, b := net.Pipe()
	defer func() { _ = a.Close() }()
	defer func() { _ = b.Close() }()
	var seen []string
	errc := make(chan error, 1)
	go func() {
		errc <- RelayFrames(a, bytes.NewReader(src.Bytes()), true, WebSocketMaxFramePayload, func(f *Frame) {
			seen = append(seen, string(f.Payload))
		})
		_ = a.Close()
	}()
	got, _ := io.ReadAll(b)
	if err := <-errc; err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("relayed bytes differ")
	}
	if strings.Join(seen[:3], "|") != "hel|p|lo" {
		t.Fatalf("observed %q", seen)
	}

	seq := []struct {
		name   string
		frames []*Frame
	}{
		{"continuation first", []*Frame{{Fin: true, Opcode: OpContinuation, Masked: true}}},
		{"new message inside one", []*Frame{
			{Fin: false, Opcode: OpText, Masked: true},
			{Fin: true, Opcode: OpBinary, Masked: true},
		}},
	}
	for _, tc := range seq {
		t.Run(tc.name, func(t *testing.T) {
			var in bytes.Buffer
			for _, f := range tc.frames {
				in.Write(frameBytes(t, f))
			}
			err := RelayFrames(io.Discard, &in, true, WebSocketMaxFramePayload, nil)
			wantReason(t, err, ReasonBadWebSocketFrame)
		})
	}
}

func TestWebSocketScopeNamed(t *testing.T) {
	if len(WebSocketScope.Checked) == 0 || len(WebSocketScope.NotChecked) == 0 {
		t.Fatal("coverage must say what is and is not checked")
	}
}
