package proto

import (
	"bytes"
	"errors"
	"io"
	"testing"
)

func mustEncode(t *testing.T, f Frame) []byte {
	t.Helper()
	b, err := f.Encode()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestFrameRoundTrip(t *testing.T) {
	f := Frame{Type: FrameTypeJSON, Payload: []byte("hello")}
	b := mustEncode(t, f)
	if want := append([]byte{0, 0, 0, 5, 1}, "hello"...); !bytes.Equal(b, want) {
		t.Fatalf("encoded %x, want %x", b, want)
	}
	frames, err := DecodeAll(b)
	if err != nil || len(frames) != 1 || frames[0].Type != 1 || string(frames[0].Payload) != "hello" {
		t.Fatalf("decoded %v, %v", frames, err)
	}
}

func TestLengthIsBigEndian(t *testing.T) {
	b := mustEncode(t, Frame{Type: 1, Payload: make([]byte, 0x010203)})
	if !bytes.Equal(b[:5], []byte{0x00, 0x01, 0x02, 0x03, 0x01}) {
		t.Fatalf("header %x", b[:5])
	}
}

func TestEmptyPayloadFrame(t *testing.T) {
	frames, err := DecodeAll([]byte{0, 0, 0, 0, 1, 0, 0, 0, 0, 1})
	if err != nil || len(frames) != 2 {
		t.Fatalf("%v, %v", frames, err)
	}
	for _, f := range frames {
		if len(f.Payload) != 0 || f.Type != 1 {
			t.Fatalf("frame %v", f)
		}
	}
}

func TestOneMebibytePayloadIsAccepted(t *testing.T) {
	b := mustEncode(t, Frame{Type: 1, Payload: bytes.Repeat([]byte("a"), MaxPayload)})
	frames, err := DecodeAll(b)
	if err != nil || len(frames) != 1 || len(frames[0].Payload) != 1_048_576 {
		t.Fatalf("%d frames, %v", len(frames), err)
	}
	f, err := NewReader(bytes.NewReader(b)).ReadFrame()
	if err != nil || len(f.Payload) != MaxPayload {
		t.Fatalf("reader: %d bytes, %v", len(f.Payload), err)
	}
}

func TestOneMebibytePlusOneIsRefused(t *testing.T) {
	var fe *FrameError
	if _, err := (Frame{Type: 1, Payload: make([]byte, MaxPayload+1)}).Encode(); !errors.As(err, &fe) {
		t.Fatalf("encode: %v", err)
	}
	err := WriteFrame(io.Discard, Frame{Type: 1, Payload: make([]byte, MaxPayload+1)})
	if !errors.As(err, &fe) {
		t.Fatalf("write: %v", err)
	}
	// The decoder refuses the length as soon as the header is complete.
	d := NewDecoder()
	if _, _, err := d.Next([]byte{0x00, 0x10, 0x00, 0x01, 0x01}); !errors.As(err, &fe) {
		t.Fatalf("decoder: %v", err)
	}
}

// countingReader counts the bytes read through it.
type countingReader struct {
	r io.Reader
	n int
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

func TestHugeLengthIsRefusedBeforeAnyPayload(t *testing.T) {
	d := NewDecoder()
	var fe *FrameError
	if _, _, err := d.Next([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0x01}); !errors.As(err, &fe) {
		t.Fatalf("decoder: %v", err)
	}
	if d.Buffered() > HeaderLength || cap(d.payload) != 0 {
		t.Fatalf("the decoder holds %d bytes, capacity %d", d.Buffered(), cap(d.payload))
	}
	// The reader stops after the header: nothing of the payload is read.
	stream := append([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0x01}, make([]byte, 64)...)
	c := &countingReader{r: bytes.NewReader(stream)}
	if _, err := NewReader(c).ReadFrame(); !errors.As(err, &fe) {
		t.Fatalf("reader: %v", err)
	}
	if c.n != HeaderLength {
		t.Fatalf("the reader read %d bytes", c.n)
	}
}

func TestLowerLimitIsHonoured(t *testing.T) {
	d := NewDecoderLimit(4)
	f, rest, err := d.Next([]byte{0, 0, 0, 4, 1, 1, 2, 3, 4, 0, 0, 0, 5, 1})
	if err != nil || f == nil || !bytes.Equal(f.Payload, []byte{1, 2, 3, 4}) {
		t.Fatalf("%v, %v", f, err)
	}
	var fe *FrameError
	if _, _, err := d.Next(rest); !errors.As(err, &fe) {
		t.Fatalf("second frame: %v", err)
	}
	// A limit above MaxPayload is lowered to it.
	if NewDecoderLimit(MaxPayload*4).limit != MaxPayload {
		t.Fatal("limit not lowered")
	}
}

func TestByteByByteDelivery(t *testing.T) {
	sent := []Frame{
		{Type: 1, Payload: []byte(`{"type":"ready"}`)},
		{Type: 1, Payload: []byte{}},
		{Type: 1, Payload: bytes.Repeat([]byte("z"), 300)},
	}
	var stream []byte
	for _, f := range sent {
		stream = append(stream, mustEncode(t, f)...)
	}
	d := NewDecoder()
	var got []Frame
	for i := range stream {
		input := stream[i : i+1]
		for {
			f, rest, err := d.Next(input)
			if err != nil {
				t.Fatal(err)
			}
			input = rest
			if f == nil {
				break
			}
			got = append(got, *f)
		}
		if len(input) != 0 {
			t.Fatalf("input left: %d bytes", len(input))
		}
		if d.Buffered() > HeaderLength+300 {
			t.Fatalf("buffered %d", d.Buffered())
		}
	}
	if err := d.Finish(); err != nil {
		t.Fatal(err)
	}
	if len(got) != len(sent) {
		t.Fatalf("got %d frames", len(got))
	}
	for i := range sent {
		if got[i].Type != sent[i].Type || !bytes.Equal(got[i].Payload, sent[i].Payload) {
			t.Fatalf("frame %d differs", i)
		}
	}
}

// oneByteReader returns one byte per call.
type oneByteReader struct{ b []byte }

func (r *oneByteReader) Read(p []byte) (int, error) {
	if len(r.b) == 0 {
		return 0, io.EOF
	}
	if len(p) == 0 {
		return 0, nil
	}
	p[0] = r.b[0]
	r.b = r.b[1:]
	return 1, nil
}

func TestReaderReadsFramesInPieces(t *testing.T) {
	a := mustEncode(t, Frame{Type: 1, Payload: []byte("first")})
	b := mustEncode(t, Frame{Type: 1, Payload: nil})
	r := NewReader(&oneByteReader{b: append(a, b...)})
	f1, err := r.ReadFrame()
	if err != nil || string(f1.Payload) != "first" {
		t.Fatalf("%v, %v", f1, err)
	}
	f2, err := r.ReadFrame()
	if err != nil || len(f2.Payload) != 0 {
		t.Fatalf("%v, %v", f2, err)
	}
	if _, err := r.ReadFrame(); !errors.Is(err, io.EOF) {
		t.Fatalf("end: %v", err)
	}
}

func TestDecoderHoldsAtMostOneFrame(t *testing.T) {
	first := mustEncode(t, Frame{Type: 1, Payload: []byte{1, 2, 3}})
	second := mustEncode(t, Frame{Type: 1, Payload: []byte{4, 5}})
	d := NewDecoder()
	f, rest, err := d.Next(append(append([]byte{}, first...), second...))
	if err != nil || f == nil || !bytes.Equal(f.Payload, []byte{1, 2, 3}) {
		t.Fatalf("%v, %v", f, err)
	}
	// The second frame is still in the caller's input, not in the decoder.
	if !bytes.Equal(rest, second) || d.Buffered() != 0 {
		t.Fatalf("rest %x, buffered %d", rest, d.Buffered())
	}
	f, rest, err = d.Next(rest)
	if err != nil || f == nil || !bytes.Equal(f.Payload, []byte{4, 5}) || len(rest) != 0 {
		t.Fatalf("%v, %x, %v", f, rest, err)
	}
	if f, _, err := d.Next(nil); f != nil || err != nil {
		t.Fatalf("%v, %v", f, err)
	}
}

func TestShortFramesAreErrors(t *testing.T) {
	for _, b := range [][]byte{{0}, {0, 0, 0}, {0, 0, 0, 3, 1}, {0, 0, 0, 3, 1, 9, 9}} {
		d := NewDecoder()
		f, _, err := d.Next(b)
		if f != nil || err != nil || d.Buffered() == 0 {
			t.Fatalf("%x: %v, %v, %d", b, f, err, d.Buffered())
		}
		var fe *FrameError
		if err := d.Finish(); !errors.As(err, &fe) {
			t.Fatalf("%x: finish %v", b, err)
		}
		if _, err := DecodeAll(b); !errors.As(err, &fe) {
			t.Fatalf("%x: DecodeAll %v", b, err)
		}
		if _, err := NewReader(bytes.NewReader(b)).ReadFrame(); !errors.As(err, &fe) {
			t.Fatalf("%x: reader %v", b, err)
		}
	}
}

func TestErrorsAreSticky(t *testing.T) {
	d := NewDecoder()
	if _, _, err := d.Next([]byte{0, 0, 0, 0, 0x09}); err == nil {
		t.Fatal("bad type accepted")
	}
	good := mustEncode(t, Frame{Type: 1})
	if _, _, err := d.Next(good); err == nil {
		t.Fatal("decoder accepted a frame after an error")
	}
	if err := d.Finish(); err == nil {
		t.Fatal("finish after an error")
	}
	r := NewReader(bytes.NewReader(append([]byte{0, 0, 0, 0, 0x09}, good...)))
	if _, err := r.ReadFrame(); err == nil {
		t.Fatal("reader: bad type accepted")
	}
	if _, err := r.ReadFrame(); err == nil {
		t.Fatal("reader accepted a frame after an error")
	}
}

func TestUnknownFrameTypeIsRefused(t *testing.T) {
	var fe *FrameError
	for _, typ := range []byte{0x00, 0x02, 0x05, 0xFF} {
		if _, err := DecodeAll([]byte{0, 0, 0, 0, typ}); !errors.As(err, &fe) {
			t.Fatalf("0x%x: %v", typ, err)
		}
		// A frame of another type that reaches a message decoder is refused
		// there too.
		f := Frame{Type: typ, Payload: []byte(`{"type":"ready"}`)}
		if _, err := DecodeGuestControlFrame(f); !errors.As(err, &fe) {
			t.Fatalf("guest control 0x%x: %v", typ, err)
		}
		if _, err := DecodeHostControlFrame(f); !errors.As(err, &fe) {
			t.Fatalf("host control 0x%x: %v", typ, err)
		}
		if _, err := DecodeGuestEventFrame(f); !errors.As(err, &fe) {
			t.Fatalf("event 0x%x: %v", typ, err)
		}
		if _, err := DecodeAckFrame(f); !errors.As(err, &fe) {
			t.Fatalf("ack 0x%x: %v", typ, err)
		}
	}
	// A decoder built for other types accepts them (the terminal channel).
	if frames, err := DecodeAll([]byte{0, 0, 0, 0, 0x05}, 0x05); err != nil || len(frames) != 1 {
		t.Fatalf("%v, %v", frames, err)
	}
}

func TestStreamErrorsPassThrough(t *testing.T) {
	boom := errors.New("boom")
	r := NewReader(io.MultiReader(bytes.NewReader([]byte{0, 0}), &errReader{boom}))
	if _, err := r.ReadFrame(); !errors.Is(err, boom) {
		t.Fatalf("%v", err)
	}
}

type errReader struct{ err error }

func (e *errReader) Read([]byte) (int, error) { return 0, e.err }

func TestPorts(t *testing.T) {
	if PortControl != 1020 || PortTerminal != 1021 || PortEvents != 1022 || PortBulk != 1023 {
		t.Fatal("ports differ")
	}
	for _, p := range []uint32{PortControl, PortTerminal, PortEvents, PortBulk} {
		if p >= FirstUnprivilegedPort {
			t.Fatalf("port %d is not privileged", p)
		}
	}
	// The shell port is privileged too.
	if PortShell != 1019 || PortShell >= FirstUnprivilegedPort {
		t.Fatalf("shell port %d", PortShell)
	}
	// The SSH port is privileged too.
	if PortSSH != 1017 || PortSSH >= FirstUnprivilegedPort {
		t.Fatalf("ssh port %d", PortSSH)
	}
	// The forward port is privileged too.
	if PortForward != 1018 || PortForward >= FirstUnprivilegedPort {
		t.Fatalf("forward port %d", PortForward)
	}
	// The browser port is privileged too.
	if PortBrowser != 1016 || PortBrowser >= FirstUnprivilegedPort {
		t.Fatalf("browser port %d", PortBrowser)
	}
	if ProtocolNumber != 19 {
		t.Fatalf("protocol number %d", ProtocolNumber)
	}
}
