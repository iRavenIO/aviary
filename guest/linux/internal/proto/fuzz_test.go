package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// Fuzz tests for every parser here (at unit level):
// any input gives a value or an error, never a panic or a hang.

// fixtureSeeds returns the framed bytes and the payload of every fixture.
func fixtureSeeds(tb testing.TB) (frames, payloads [][]byte) {
	tb.Helper()
	entries, err := os.ReadDir(fixtureDir)
	if err != nil {
		tb.Fatal(err)
	}
	for _, e := range entries {
		name := e.Name()
		switch {
		case name == "cases.json" || name == "limits.json":
		case strings.HasSuffix(name, ".hex"):
			frames = append(frames, fixtureHex(tb, strings.TrimSuffix(name, ".hex")))
		case strings.HasSuffix(name, ".json"):
			payloads = append(payloads, fixtureJSON(tb, strings.TrimSuffix(name, ".json")))
		}
	}
	return frames, payloads
}

// FuzzFrame checks that the push decoder, delivered in pieces of any size,
// and the stream reader agree with DecodeAll, and that accepted frames
// encode back to the input.
func FuzzFrame(f *testing.F) {
	frames, payloads := fixtureSeeds(f)
	for _, b := range frames {
		f.Add(b, uint8(0))
		f.Add(b, uint8(3))
	}
	for _, p := range payloads {
		framed, err := Frame{Type: FrameTypeJSON, Payload: p}.Encode()
		if err != nil {
			f.Fatal(err)
		}
		f.Add(append(framed, framed...), uint8(7))
	}
	f.Add([]byte{0x00, 0x10, 0x00, 0x00, 0x01}, uint8(1))
	f.Add([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0x01}, uint8(1))
	f.Fuzz(func(t *testing.T, data []byte, piece uint8) {
		all, errAll := DecodeAll(data)

		size := int(piece%31) + 1
		d := NewDecoder()
		var pieces []Frame
		var errPieces error
	feed:
		for i := 0; i < len(data); i += size {
			input := data[i:min(i+size, len(data))]
			for {
				fr, rest, err := d.Next(input)
				if err != nil {
					errPieces = err
					break feed
				}
				if d.Buffered() > HeaderLength+MaxPayload {
					t.Fatalf("the decoder holds %d bytes", d.Buffered())
				}
				input = rest
				if fr == nil {
					break
				}
				pieces = append(pieces, *fr)
			}
			if len(input) != 0 {
				t.Fatalf("%d bytes of input were not used", len(input))
			}
		}
		if errPieces == nil {
			errPieces = d.Finish()
		}

		r := NewReader(bytes.NewReader(data))
		var read []Frame
		var errRead error
		for {
			fr, err := r.ReadFrame()
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				errRead = err
				break
			}
			read = append(read, fr)
		}

		if (errAll == nil) != (errPieces == nil) || (errAll == nil) != (errRead == nil) {
			t.Fatalf("DecodeAll %v, in pieces %v, reader %v", errAll, errPieces, errRead)
		}
		if errAll != nil {
			var fe *FrameError
			if !errors.As(errAll, &fe) || !errors.As(errPieces, &fe) || !errors.As(errRead, &fe) {
				t.Fatalf("not a FrameError: %v, %v, %v", errAll, errPieces, errRead)
			}
			return
		}
		if !sameFrames(all, pieces) || !sameFrames(all, read) {
			t.Fatal("the decoders disagree")
		}
		var again []byte
		for _, fr := range all {
			b, err := fr.Encode()
			if err != nil {
				t.Fatal(err)
			}
			again = append(again, b...)
		}
		if !bytes.Equal(again, data) {
			t.Fatal("frames do not encode back to the input")
		}
	})
}

// FuzzTerminal checks the terminal channel: the push decoder, the stream
// reader and DecodeAllTerminal agree, no frame is larger than the limit, and
// a frame that decodes in a direction encodes back to the same bytes.
func FuzzTerminal(f *testing.F) {
	frames, _ := fixtureSeeds(f)
	for _, b := range frames {
		f.Add(b, uint8(0))
		f.Add(b, uint8(5))
	}
	f.Add([]byte{0x00, 0x01, 0x00, 0x01, 0x01}, uint8(1))
	f.Add([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0x01}, uint8(1))
	f.Fuzz(func(t *testing.T, data []byte, piece uint8) {
		all, errAll := DecodeAllTerminal(data)

		size := int(piece%31) + 1
		d := NewTerminalDecoder()
		var pieces []Frame
		var errPieces error
	feed:
		for i := 0; i < len(data); i += size {
			input := data[i:min(i+size, len(data))]
			for {
				fr, rest, err := d.Next(input)
				if err != nil {
					errPieces = err
					break feed
				}
				if d.Buffered() > HeaderLength+TerminalPayloadBytes {
					t.Fatalf("the decoder holds %d bytes", d.Buffered())
				}
				input = rest
				if fr == nil {
					break
				}
				pieces = append(pieces, *fr)
			}
		}
		if errPieces == nil {
			errPieces = d.Finish()
		}

		r := NewTerminalReader(bytes.NewReader(data))
		var read []Frame
		var errRead error
		for {
			fr, err := r.ReadFrame()
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				errRead = err
				break
			}
			read = append(read, fr)
		}

		if (errAll == nil) != (errPieces == nil) || (errAll == nil) != (errRead == nil) {
			t.Fatalf("DecodeAllTerminal %v, in pieces %v, reader %v", errAll, errPieces, errRead)
		}
		if errAll != nil {
			var fe *FrameError
			if !errors.As(errAll, &fe) || !errors.As(errPieces, &fe) || !errors.As(errRead, &fe) {
				t.Fatalf("not a FrameError: %v, %v, %v", errAll, errPieces, errRead)
			}
			return
		}
		if !sameFrames(all, pieces) || !sameFrames(all, read) {
			t.Fatal("the decoders disagree")
		}
		for _, fr := range all {
			if len(fr.Payload) > TerminalPayloadBytes {
				t.Fatalf("a frame of %d bytes", len(fr.Payload))
			}
			for _, dir := range []TerminalDirection{ToGuest, FromGuest} {
				m, err := DecodeTerminalFrame(fr, dir)
				if err != nil {
					var me *MessageError
					if !errors.As(err, &me) {
						t.Fatalf("not a MessageError: %v", err)
					}
					continue
				}
				if err := m.Validate(); err != nil || !m.AllowedIn(dir) {
					t.Fatalf("a decoded frame fails its own checks: %v", err)
				}
				want, err := fr.Encode()
				if err != nil {
					t.Fatal(err)
				}
				got, err := MarshalTerminalFrame(m, dir)
				if err != nil || !bytes.Equal(got, want) {
					t.Fatalf("encodes to %x, %v, want %x", got, err, want)
				}
			}
		}
	})
}

func sameFrames(a, b []Frame) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].Type != b[i].Type || !bytes.Equal(a[i].Payload, b[i].Payload) {
			return false
		}
	}
	return true
}

type decodeFunc func([]byte) (Message, error)

var messageDecoders = map[string]decodeFunc{
	"control, guest to host": func(b []byte) (Message, error) { return DecodeGuestControl(b) },
	"control, host to guest": func(b []byte) (Message, error) { return DecodeHostControl(b) },
	"events, guest to host":  func(b []byte) (Message, error) { return DecodeGuestEvent(b) },
	"events, host to guest":  func(b []byte) (Message, error) { return DecodeAck(b) },
}

// FuzzControl runs every message decoder of both channels on any payload.
// An accepted payload must be valid JSON by encoding/json too, so the strict
// reader accepts no more than the standard. Its value must encode, decode to
// the same value, and encode to the same bytes again.
func FuzzControl(f *testing.F) {
	_, payloads := fixtureSeeds(f)
	for _, p := range payloads {
		f.Add(p)
	}
	for _, s := range []string{
		`{"type":"hello","protocolNumber":1,"guestVersion":"1","os":"x","bootTime":0,"imageId":""}`,
		`{"type":"status","state":"a\u0000"}`, `{"type":"status","state":"\ud800"}`,
		`{"type":"heartbeat","sequence":-0,"time":0}`, `[[[[[[[[[]]]]]]]]]`, "\ufeff{}",
		`{"type":"ack","sequence":9007199254740992}`, `{"type":"ready","type":"ready"}`,
		`{"type":"accessRequest","id":"0123456789abcdef0123456789abcdef","kind":"host","target":"example.com","port":443,"reason":"docs"}`,
		`{"type":"accessRequest","id":"a","kind":"folder","target":"/home/agent/x","port":0,"reason":""}`,
		`{"type":"accessRequest","id":"a","kind":"host","target":"a\u0000b","port":0,"reason":""}`,
		`{"type":"accessRequest","id":"a","kind":"host","target":"a\nb","port":65536,"reason":"\u2028"}`,
		`{"type":"sshAgentRequest","id":1,"message":"Cw=="}`,
		`{"type":"sshAgentRequest","id":0,"message":""}`,
		`{"type":"sshAgentReply","id":1}`, `{"type":"sshAgentReply","id":1,"message":"DA=="}`,
		`{"type":"sshAgentReply","id":9007199254740992,"message":"!"}`,
		`{"type":"accessAnswer","id":"0123456789abcdef0123456789abcdef","allowed":true}`,
		`{"type":"accessAnswer","id":"a","allowed":false}`, `{"type":"accessAnswer","id":"a b","allowed":1}`,
		`{"type":"accessRequest","id":"a","kind":"root","target":"root","port":0,"reason":"apt-get install jq"}`,
		`{"type":"accessRequest","id":"a","kind":"root","target":"admin","port":0,"reason":""}`,
		`{"type":"accessRequest","id":"a","kind":"root-release","target":"root","port":0,"reason":""}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":"session"}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":"once"}`,
		`{"type":"accessAnswer","id":"a","allowed":true,"grant":"always"}`,
		`{"type":"accessRequest","id":"a","kind":"path","target":".git/hooks/pre-commit","port":0,"reason":"hook"}`,
		`{"type":"accessRequest","id":"a","kind":"path","target":"../etc","port":0,"reason":""}`,
		`{"type":"accessRequest","id":"a","kind":"path","target":".envrc","port":22,"reason":""}`,
	} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, payload []byte) {
		for name, decode := range messageDecoders {
			m, err := decode(payload)
			if err != nil {
				var me *MessageError
				if !errors.As(err, &me) {
					t.Fatalf("%s: not a MessageError: %v", name, err)
				}
				continue
			}
			if !json.Valid(payload) {
				t.Fatalf("%s accepted what encoding/json calls invalid: %q", name, payload)
			}
			if err := m.Validate(); err != nil {
				t.Fatalf("%s: a decoded value fails validation: %v", name, err)
			}
			out, err := Marshal(m)
			if err != nil {
				t.Fatalf("%s: a decoded value does not encode: %v", name, err)
			}
			back, err := decode(out)
			if err != nil {
				t.Fatalf("%s: the encoding does not decode: %v\n%s", name, err, out)
			}
			if !reflect.DeepEqual(back, m) {
				t.Fatalf("%s: %#v decodes back as %#v", name, m, back)
			}
			again, err := Marshal(back)
			if err != nil || !bytes.Equal(again, out) {
				t.Fatalf("%s: the encoding is not stable: %s, %v", name, again, err)
			}
			if _, err := MarshalFrame(m); err != nil {
				t.Fatalf("%s: %v", name, err)
			}
		}
	})
}

// FuzzAccessLine runs the reader of the access socket's line on any input:
// an error or a line whose every field is within its bounds, never a panic.
func FuzzAccessLine(f *testing.F) {
	for _, s := range []string{
		`{"kind":"host","target":"example.com","port":443,"reason":"docs"}`,
		`{"kind":"folder","target":"/home/agent/data"}`, `{"kind":"port","target":"localhost","port":8080}`,
		`{"kind":"host","target":"a\u0000b"}`, `{"kind":"host","target":"a\nb"}`,
		`{"kind":"host","target":"a","target":"b"}`, `{"kind":"host","target":"a","reason":"\u0085\ud800"}`,
		`{"kind":"nope","target":"a"}`, `{"kind":"host","target":"a","port":-1}`, `[]`, `{`,
		`{"kind":"root","target":"root","reason":"apt-get install -y jq"}`, `{"kind":"root","target":"x"}`,
		`{"kind":"root-release","target":"root"}`, `{"kind":"root-release","target":"root","port":1}`,
		`{"kind":"path","target":".claude/settings.json","reason":"settings"}`, `{"kind":"path","target":"/etc"}`,
		`{"kind":"path","target":"a/./b"}`, `{"kind":"path","target":".envrc","port":1}`,
	} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, line []byte) {
		a, err := DecodeAccessLine(line)
		if err != nil {
			return
		}
		if !json.Valid(line) {
			t.Fatalf("accepted what encoding/json calls invalid: %q", line)
		}
		if a.Kind == AccessKindRootRelease {
			// A local line only, never a frame.
			if a.Target != AccessTargetRoot || a.Port != 0 {
				t.Fatalf("accepted a release with target %q port %d", a.Target, a.Port)
			}
			return
		}
		if a.Kind == AccessKindPath && (a.Port != 0 || !allowed(a.Target, cleanRelativePath)) {
			t.Fatalf("accepted a path request with target %q port %d", a.Target, a.Port)
		}
		m := AccessRequest{ID: "a", Kind: a.Kind, Target: a.Target, Port: a.Port, Reason: a.Reason}
		if err := m.Validate(); err != nil {
			t.Fatalf("an accepted line makes an invalid frame: %v", err)
		}
	})
}

// TestFuzzSeedsDecode makes sure the fuzz seeds are read: a missing fixture
// folder would leave the fuzz tests with nothing.
func TestFuzzSeedsDecode(t *testing.T) {
	frames, payloads := fixtureSeeds(t)
	hexFiles, jsonFiles := map[string]bool{}, map[string]bool{}
	for _, c := range loadCases(t) {
		hexFiles[c.File] = true
		if c.Expect != "refuseFrame" && c.Channel != "terminal" {
			jsonFiles[c.File] = true
		}
	}
	if len(frames) != len(hexFiles) || len(payloads) != len(jsonFiles) || len(frames) < 100 {
		t.Fatalf("%d framed seeds for %d files, %d payload seeds for %d files",
			len(frames), len(hexFiles), len(payloads), len(jsonFiles))
	}
}

// FuzzContainerFrames runs the decoders on container frames: an
// error, or a container message whose every field is within its bounds and
// that encodes back to itself, never a panic. It also checks that
// CleanContainerText makes a text a row may carry out of any input.
func FuzzContainerFrames(f *testing.F) {
	id := "0123456789ab"
	for _, s := range []string{
		`{"type":"containers","containers":[]}`,
		`{"type":"containers","containers":[{"id":"` + id + `","name":"web","image":"nginx","ports":"8080->80/tcp","project":"app","state":"running","exitCode":0,"startedAt":1}]}`,
		`{"type":"containers","containers":[{"id":"` + id + `","name":"a\u0000","image":"","ports":"","project":"","state":"running","exitCode":0,"startedAt":0}]}`,
		`{"type":"containers","containers":[{"id":"../x/` + id + `","name":"","image":"","ports":"","project":"","state":"paused","exitCode":256,"startedAt":-1}]}`,
		`{"type":"containerLog","id":"` + id + `","sequence":0,"data":"aGVsbG8K"}`,
		`{"type":"containerLog","id":"` + id + `","sequence":0,"data":""}`,
		`{"type":"containerWatch","on":true}`, `{"type":"containerWatch","on":1}`,
		`{"type":"containerLogWatch","id":"` + id + `","on":false}`,
		`{"type":"containerAction","id":"` + id + `","action":"remove"}`,
		`{"type":"containerAction","id":"` + id + `/../x","action":"kill"}`,
	} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, payload []byte) {
		clean := CleanContainerText(string(payload))
		if err := (check{context: "fuzz"}).str(clean, "text", singleLine, ContainerTextBytes, true); err != nil {
			t.Fatalf("CleanContainerText(%q) = %q: %v", payload, clean, err)
		}
		var m Message
		if g, err := DecodeGuestControl(payload); err == nil {
			m = g
		} else if h, err := DecodeHostControl(payload); err == nil {
			m = h
		} else {
			return
		}
		switch v := m.(type) {
		case Containers:
			if len(v.Rows) > ContainerRows {
				t.Fatalf("%d rows", len(v.Rows))
			}
			for _, r := range v.Rows {
				if !IsContainerID(r.ID) || !slices.Contains(ContainerStates, r.State) {
					t.Fatalf("row %#v", r)
				}
			}
		case ContainerLog:
			if !IsContainerID(v.ID) || len(v.Data) == 0 || len(v.Data) > ContainerLogBytes {
				t.Fatalf("log %q, %d bytes", v.ID, len(v.Data))
			}
		case ContainerLogWatch:
			if !IsContainerID(v.ID) {
				t.Fatalf("log watch %q", v.ID)
			}
		case ContainerAction:
			if !IsContainerID(v.ID) || !slices.Contains(ContainerActions, v.Action) {
				t.Fatalf("action %#v", v)
			}
		default:
			return
		}
		out, err := Marshal(m)
		if err != nil {
			t.Fatalf("a decoded %s does not encode: %v", m.Type(), err)
		}
		if _, err := MarshalFrame(m); err != nil {
			t.Fatalf("%s: %v", m.Type(), err)
		}
		if again, err := Marshal(m); err != nil || !bytes.Equal(again, out) {
			t.Fatalf("%s: the encoding is not stable", m.Type())
		}
	})
}
