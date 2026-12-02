package wire

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"sync"
	"testing"
)

func header(n uint32) []byte { return binary.BigEndian.AppendUint32(nil, n) }

func TestFrameRoundTrip(t *testing.T) {
	var buf bytes.Buffer
	w := NewWriter(&buf)
	for _, p := range [][]byte{[]byte("a"), []byte(`{"x":1}`), bytes.Repeat([]byte("z"), MaxFrameBytes)} {
		if err := w.WriteFrame(p); err != nil {
			t.Fatal(err)
		}
	}
	r := NewReader(&buf)
	for _, want := range []int{1, 7, MaxFrameBytes} {
		p, err := r.ReadFrame()
		if err != nil || len(p) != want {
			t.Fatalf("got %d bytes, %v; want %d", len(p), err, want)
		}
	}
	if _, err := r.ReadFrame(); err != io.EOF {
		t.Fatalf("want io.EOF at a frame boundary, got %v", err)
	}
}

// countingReader counts the bytes handed out, to show an oversize frame is
// refused before its payload is read.
type countingReader struct {
	r io.Reader
	n int
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

func TestFrameRefusals(t *testing.T) {
	big := append(header(MaxFrameBytes+1), bytes.Repeat([]byte("x"), MaxFrameBytes+1)...)
	cases := []struct {
		name  string
		input []byte
		want  error
	}{
		{"zero length", header(0), ErrEmptyFrame},
		{"one over the limit", big, ErrFrameTooLarge},
		{"largest length", append(header(0xffffffff), 'x'), ErrFrameTooLarge},
		{"partial header", []byte{0, 0}, ErrTruncated},
		{"truncated payload", append(header(10), "abc"...), ErrTruncated},
		{"header only", header(5), ErrTruncated},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cr := &countingReader{r: bytes.NewReader(c.input)}
			r := NewReader(cr)
			_, err := r.ReadFrame()
			if !errors.Is(err, c.want) {
				t.Fatalf("got %v, want %v", err, c.want)
			}
			if c.want == ErrFrameTooLarge && cr.n != HeaderBytes {
				t.Fatalf("read %d bytes of an oversize frame, want only the header", cr.n)
			}
			// The reader stays failed: no later frame is trusted.
			if _, err := r.ReadFrame(); !errors.Is(err, ErrReaderFailed) {
				t.Fatalf("second read: got %v, want ErrReaderFailed", err)
			}
		})
	}
}

func TestFrameStopsAfterBadFrameEvenIfValidOneFollows(t *testing.T) {
	var in []byte
	in = append(in, header(0)...)
	in = append(in, header(2)...)
	in = append(in, "{}"...)
	r := NewReader(bytes.NewReader(in))
	if _, err := r.ReadFrame(); !errors.Is(err, ErrEmptyFrame) {
		t.Fatal(err)
	}
	if p, err := r.ReadFrame(); err == nil {
		t.Fatalf("read %q after a bad frame", p)
	}
}

// Two frames whose bytes are interleaved on one stream, as two senders
// without a lock would produce, never decode as a message.
func TestInterleavedFramesRefused(t *testing.T) {
	a, _ := Encode(Stop{Reason: "first"})
	b, _ := Encode(Stop{Reason: "second"})
	fa, _ := AppendFrame(nil, a)
	fb, _ := AppendFrame(nil, b)
	var mixed []byte
	for i := 0; i < len(fa) || i < len(fb); i++ {
		if i < len(fa) {
			mixed = append(mixed, fa[i])
		}
		if i < len(fb) {
			mixed = append(mixed, fb[i])
		}
	}
	r := NewReader(bytes.NewReader(mixed))
	m, err := ReadMessage(r, ControlChannel)
	if err == nil {
		t.Fatalf("decoded %v from an interleaved stream", m)
	}
	if err == io.EOF {
		t.Fatal("interleaved stream ended cleanly")
	}
	if _, err := ReadMessage(r, ControlChannel); !errors.Is(err, ErrReaderFailed) {
		t.Fatalf("reader went on after an interleaved stream: %v", err)
	}

	// A frame header in the middle of another frame's payload: the outer
	// frame's JSON breaks.
	inner, _ := AppendFrame(nil, b)
	spliced := append(append(append([]byte{}, a[:5]...), inner...), a[5:]...)
	outer, _ := AppendFrame(nil, spliced)
	if _, err := ReadMessage(NewReader(bytes.NewReader(outer)), ControlChannel); err == nil {
		t.Fatal("a frame spliced into another was accepted")
	}
}

// Concurrent senders on one Writer never interleave (run with -race).
func TestWriterConcurrentSendersDoNotInterleave(t *testing.T) {
	var buf bytes.Buffer
	w := NewWriter(&buf)
	var wg sync.WaitGroup
	const senders, each = 8, 50
	for i := 0; i < senders; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < each; j++ {
				if err := WriteMessage(w, Stop{Reason: "sender"}); err != nil {
					t.Error(err)
				}
			}
		}()
	}
	wg.Wait()
	r := NewReader(&buf)
	n := 0
	for {
		_, err := ReadMessage(r, ControlChannel)
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		n++
	}
	if n != senders*each {
		t.Fatalf("read %d messages, want %d", n, senders*each)
	}
}

func TestAppendFrameRefusals(t *testing.T) {
	if _, err := AppendFrame(nil, nil); !errors.Is(err, ErrEmptyFrame) {
		t.Fatal(err)
	}
	if _, err := AppendFrame(nil, make([]byte, MaxFrameBytes+1)); !errors.Is(err, ErrFrameTooLarge) {
		t.Fatal(err)
	}
	if err := NewWriter(io.Discard).WriteFrame(nil); !errors.Is(err, ErrEmptyFrame) {
		t.Fatal(err)
	}
}
