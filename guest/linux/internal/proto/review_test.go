package proto

// Review tests of plan task 22 (independent review of the vsock protocol).
//
// A test named after a finding (R22-n) fails today and is skipped. To enable
// it once the finding is fixed, delete its t.Skip line. Every other test here
// passes today and only strengthens coverage.

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"strings"
	"testing"
)

// readCounter counts the bytes a Reader takes from its source.
type readCounter struct {
	r io.Reader
	n int
}

func (c *readCounter) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

// The length is checked against the limit on the 5 header bytes alone, for
// every length the field can hold, including the sign bit and 0xFFFFFFFF.
func TestReviewLengthIsCheckedBeforeAnyPayloadIsRead(t *testing.T) {
	for _, length := range []uint32{MaxPayload + 1, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF} {
		header := []byte{byte(length >> 24), byte(length >> 16), byte(length >> 8), byte(length), FrameTypeJSON}
		src := &readCounter{r: io.MultiReader(bytes.NewReader(header), strings.NewReader(strings.Repeat("x", 4096)))}
		_, err := NewReader(src).ReadFrame()
		var fe *FrameError
		if !errors.As(err, &fe) {
			t.Fatalf("length %#x: error %v, want a FrameError", length, err)
		}
		if src.n != HeaderLength {
			t.Fatalf("length %#x: read %d bytes, want only the %d header bytes", length, src.n, HeaderLength)
		}

		d := NewDecoder()
		_, _, err = d.Next(append(header, 'x'))
		if !errors.As(err, &fe) {
			t.Fatalf("decoder, length %#x: error %v", length, err)
		}
		if d.Buffered() > HeaderLength {
			t.Fatalf("decoder, length %#x: holds %d bytes", length, d.Buffered())
		}
		if _, _, err := d.Next([]byte{0, 0, 0, 0, FrameTypeJSON}); err == nil {
			t.Fatalf("decoder, length %#x: took a frame after a refusal", length)
		}
	}
}

// A refused type is caught on the header too, before the payload arrives.
func TestReviewTypeIsCheckedBeforeAnyPayloadIsRead(t *testing.T) {
	header := []byte{0, 0, 0x10, 0, 0x02}
	src := &readCounter{r: io.MultiReader(bytes.NewReader(header), strings.NewReader(strings.Repeat("x", 4096)))}
	_, err := NewReader(src).ReadFrame()
	var fe *FrameError
	if !errors.As(err, &fe) || src.n != HeaderLength {
		t.Fatalf("error %v after %d bytes", err, src.n)
	}
}

// Amendment A1: every guest port is below 1024, so only root can bind it in
// the guest, and the four ports are distinct.
func TestReviewEveryGuestPortIsPrivileged(t *testing.T) {
	ports := []uint32{PortControl, PortTerminal, PortEvents, PortBulk}
	seen := map[uint32]bool{}
	for _, p := range ports {
		if p >= FirstUnprivilegedPort || FirstUnprivilegedPort != 1024 {
			t.Fatalf("port %d is not below 1024", p)
		}
		if seen[p] {
			t.Fatalf("port %d twice", p)
		}
		seen[p] = true
	}
}

// R22-1: a manifest that passes Validate must fit in one frame. Today the
// limits allow 16,384 packages of up to 256-byte fields, far more than the
// 1 MiB frame holds, so a valid manifest cannot be sent.
func TestReviewR22_1ValidManifestFitsAFrame(t *testing.T) {
	// To enable once R22-1 is fixed: delete the next line.
	t.Skip("R22-1: a manifest within the limits can be larger than one frame")

	packages := make([]ManifestPackage, 0, Packages)
	for i := range Packages {
		packages = append(packages, ManifestPackage{
			Name:         fmt.Sprintf("lib%s-dev-%05d", strings.Repeat("x", 12), i),
			Version:      "1.2.3-4ubuntu5.6~24.04.1",
			Architecture: "arm64",
		})
	}
	m := Manifest{Packages: packages, RuntimeVersions: []ManifestEntry{}, SetuidFiles: []SetuidFile{}}
	if err := m.Validate(); err != nil {
		t.Fatalf("the manifest is not valid: %v", err)
	}
	if _, err := MarshalFrame(m); err != nil {
		t.Fatalf("a valid manifest cannot be framed: %v", err)
	}
}

// R22-2, guest half (passes today): an agent that restarts in the same boot
// starts its events at sequence 1 again, with bytes identical to the first
// run's, and refuses the host's acknowledgement of the old run's events. The
// host keeps the old run's last sequence number, so it drops the new events
// as duplicates and its acknowledgement closes the channel again. Nothing on
// the wire lets the host tell the two runs apart.
func TestReviewRestartedOutboxReusesSequenceNumbers(t *testing.T) {
	first, second := NewOutbox(0), NewOutbox(0)
	var a, b bytes.Buffer
	for _, o := range []*Outbox{first, second} {
		for range 3 {
			if _, err := o.Send(StepOutput{Index: 0, Stream: StreamStdout, Data: []byte("x\n")}); err != nil {
				t.Fatal(err)
			}
		}
	}
	if _, err := first.Attach(&a); err != nil {
		t.Fatal(err)
	}
	if _, err := second.Attach(&b); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(a.Bytes(), b.Bytes()) {
		t.Fatal("the two runs' events differ")
	}
	// The host acknowledged 500 events of the first run.
	var me *MessageError
	if err := second.Acknowledge(Ack{Sequence: 500}); !errors.As(err, &me) {
		t.Fatalf("acknowledgement of unsent events: %v", err)
	}
	if second.Pending() != 3 {
		t.Fatalf("pending %d", second.Pending())
	}
}

// Acknowledgements: cumulative, a lower one changes nothing, one beyond the
// last event is refused, and an out-of-range one is refused by the parser.
func TestReviewAcknowledgementBounds(t *testing.T) {
	o := NewOutbox(0)
	for range 5 {
		if _, err := o.Send(StepOutput{Index: 1, Stream: StreamStderr, Data: []byte("e")}); err != nil {
			t.Fatal(err)
		}
	}
	if err := o.Acknowledge(Ack{Sequence: 3}); err != nil || o.Pending() != 2 {
		t.Fatalf("ack 3: %v, pending %d", err, o.Pending())
	}
	if err := o.Acknowledge(Ack{Sequence: 1}); err != nil || o.Pending() != 2 {
		t.Fatalf("ack 1 after 3: %v, pending %d", err, o.Pending())
	}
	if err := o.Acknowledge(Ack{Sequence: 6}); err == nil {
		t.Fatal("ack of an event never sent was taken")
	}
	for _, payload := range []string{
		`{"sequence":9007199254740992,"type":"ack"}`,
		`{"sequence":-1,"type":"ack"}`,
		`{"sequence":1.0,"type":"ack"}`,
		`{"sequence":1e0,"type":"ack"}`,
	} {
		if _, err := DecodeAck([]byte(payload)); err == nil {
			t.Fatalf("%s was taken", payload)
		}
	}
}

// Swift compares member names by canonical equivalence, Go by bytes (json.go
// notes this). The Kelvin sign U+212A is canonically equivalent to "K". Both
// sides must refuse an environment that holds both spellings; Swift calls it
// a duplicate, Go refuses the non-ASCII name.
func TestReviewCanonicallyEquivalentNamesAreRefused(t *testing.T) {
	payload := `{"buildId":"b","caCertificate":"","environment":{"K":"a","K":"b"},"type":"configureBuild"}`
	if _, err := DecodeHostControl([]byte(payload)); err == nil {
		t.Fatal("an environment with a Kelvin sign name was taken")
	}
	raw := "{\"buildId\":\"b\",\"caCertificate\":\"\",\"environment\":{\"K\":\"a\",\"K\":\"b\"},\"type\":\"configureBuild\"}"
	if _, err := DecodeHostControl([]byte(raw)); err == nil {
		t.Fatal("an environment with a raw Kelvin sign name was taken")
	}
}
