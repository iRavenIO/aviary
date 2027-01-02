package wire

import (
	"bytes"
	"errors"
	"io"
	"testing"
)

// FuzzFrame feeds arbitrary bytes to the frame reader and decodes every
// frame it returns on both channels. The reader must never return an empty
// or oversize payload, must stop for good after an error, and every message
// the decoders accept must encode and decode back to the same bytes.
func FuzzFrame(f *testing.F) {
	for _, m := range samples(f) {
		p, err := Encode(m)
		if err != nil {
			f.Fatal(err)
		}
		fr, _ := AppendFrame(nil, p)
		f.Add(fr)
		f.Add(fr[:len(fr)/2])
	}
	f.Add(header(0))
	f.Add(header(MaxFrameBytes + 1))
	f.Add([]byte{0, 0, 0})
	f.Fuzz(func(t *testing.T, data []byte) {
		r := NewReader(bytes.NewReader(data))
		for i := 0; i < 64; i++ {
			p, err := r.ReadFrame()
			if err != nil {
				if err != io.EOF {
					if _, again := r.ReadFrame(); !errors.Is(again, ErrReaderFailed) {
						t.Fatalf("reader went on after %v", err)
					}
				}
				return
			}
			if len(p) == 0 || len(p) > MaxFrameBytes {
				t.Fatalf("payload of %d bytes", len(p))
			}
			checkDecode(t, ControlChannel, p)
			checkDecode(t, RecordChannel, p)
		}
	})
}

func checkDecode(t *testing.T, ch Channel, payload []byte) {
	m, err := Decode(ch, payload)
	if err != nil {
		return
	}
	if ChannelOf(m.Type()) != ch {
		t.Fatalf("%s accepted on the wrong channel", m.Type())
	}
	enc, err := Encode(m)
	if err != nil {
		t.Fatalf("accepted %s does not encode: %v", m.Type(), err)
	}
	m2, err := Decode(ch, enc)
	if err != nil {
		t.Fatalf("re-encoded %s does not decode: %v", m.Type(), err)
	}
	enc2, err := Encode(m2)
	if err != nil || !bytes.Equal(enc, enc2) {
		t.Fatalf("%s is not stable through the wire", m.Type())
	}
}

// fuzzBody fuzzes the decoder of one message type with body bytes, seeded
// with that type's samples.
func fuzzBody(f *testing.F, typ Type) {
	dec := registry[typ].decode
	for _, m := range samples(f) {
		if m.Type() != typ {
			continue
		}
		p, err := Encode(m)
		if err != nil {
			f.Fatal(err)
		}
		var env envelope
		if err := decodeStrict(p, &env); err != nil {
			f.Fatal(err)
		}
		f.Add([]byte(env.Body))
	}
	f.Add([]byte(`{}`))
	if typ == TypeInjectorConfig {
		f.Add([]byte(`{"credentials":[],"allowPrivate":[],"blockRanges":0,"given":[{"slot":"model","header":"x-api-key","placeholder":"avx_ph_model_0123456789abcdef"}]}`))
	}
	f.Add([]byte(`{"a":1,"a":2}`))
	f.Fuzz(func(t *testing.T, body []byte) {
		m, err := dec(body)
		if err != nil {
			return
		}
		if m.Type() != typ {
			t.Fatalf("decoder of %s returned %s", typ, m.Type())
		}
		enc, err := Encode(m)
		if err != nil {
			t.Fatalf("accepted %s does not encode: %v", typ, err)
		}
		checkDecode(t, ChannelOf(typ), enc)
	})
}

func FuzzDecodeStart(f *testing.F)          { fuzzBody(f, TypeStart) }
func FuzzDecodeInjectorConfig(f *testing.F) { fuzzBody(f, TypeInjectorConfig) }
func FuzzDecodeAllowRule(f *testing.F)      { fuzzBody(f, TypeAllowRule) }
func FuzzDecodeRemoveRule(f *testing.F)     { fuzzBody(f, TypeRemoveRule) }
func FuzzDecodeSetMode(f *testing.F)        { fuzzBody(f, TypeSetMode) }
func FuzzDecodeSetCredential(f *testing.F)  { fuzzBody(f, TypeSetCredential) }
func FuzzDecodeStop(f *testing.F)           { fuzzBody(f, TypeStop) }
func FuzzDecodeBlockRanges(f *testing.F)    { fuzzBody(f, TypeBlockRanges) }
func FuzzDecodeConnection(f *testing.F)     { fuzzBody(f, TypeConnection) }
func FuzzDecodeExchange(f *testing.F)       { fuzzBody(f, TypeExchange) }
func FuzzDecodeModelCallLimit(f *testing.F) { fuzzBody(f, TypeModelCallLimit) }
func FuzzDecodeModelGatewayCeiling(f *testing.F) {
	fuzzBody(f, TypeModelGatewayCeiling)
}
func FuzzDecodeCloneLoginGone(f *testing.F) { fuzzBody(f, TypeCloneLoginGone) }
func FuzzDecodeSealedSecret(f *testing.F)   { fuzzBody(f, TypeSealedSecret) }
func FuzzDecodeSealingKey(f *testing.F)     { fuzzBody(f, TypeSealingKey) }
func FuzzDecodeSecretOpened(f *testing.F)   { fuzzBody(f, TypeSecretOpened) }
func FuzzDecodeDropCounters(f *testing.F)   { fuzzBody(f, TypeDropCounters) }
func FuzzDecodeAlert(f *testing.F)          { fuzzBody(f, TypeAlert) }
func FuzzDecodeCACertificate(f *testing.F)  { fuzzBody(f, TypeCACertificate) }
func FuzzDecodeEvent(f *testing.F)          { fuzzBody(f, TypeEvent) }
func FuzzDecodeCapture(f *testing.F)        { fuzzBody(f, TypeCapture) }
func FuzzDecodeLineConfig(f *testing.F)     { fuzzBody(f, TypeLineConfig) }
func FuzzDecodeLineKey(f *testing.F)        { fuzzBody(f, TypeLineKey) }
func FuzzDecodeLineState(f *testing.F)      { fuzzBody(f, TypeLineState) }
