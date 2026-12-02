// Package wire is the format of the control and record channels between
// aviaryd and the gateway helpers (spec 14.4, plan M3 rulings G8, G12, G15).
//
// A channel carries frames. A frame is a 4-byte big-endian length followed by
// that many bytes of JSON. The JSON is one envelope with a version, a message
// type and a body. Decoding is strict: unknown fields, duplicate keys, wrong
// types, missing required fields, trailing bytes and invalid UTF-8 are all
// refused. Each side treats what it reads as untrusted data: a helper that
// parses guest bytes may be compromised, so aviaryd must not trust records.
//
// Errors never quote the bytes of a frame, so a secret inside a malformed
// frame cannot reach a log line through an error text.
package wire

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"sync"
)

// Frame limits (spec 14.4 and ruling G15).
const (
	// HeaderBytes is the size of the length prefix.
	HeaderBytes = 4
	// MaxFrameBytes is the largest payload a frame may carry, not counting
	// the length prefix. Spec 14.4 gives 1 MiB per frame.
	MaxFrameBytes = 1 << 20
)

// Frame errors. A Reader that returns one of them is finished: the stream
// has no reliable frame boundary after a bad frame.
var (
	ErrEmptyFrame    = errors.New("wire: zero-length frame refused")
	ErrFrameTooLarge = errors.New("wire: frame larger than 1 MiB refused")
	ErrTruncated     = errors.New("wire: truncated frame")
	ErrReaderFailed  = errors.New("wire: reader stopped after an earlier error")
)

// Reader reads frames from one stream. It is not safe for concurrent use.
// After any error other than a clean io.EOF between frames it refuses every
// later read.
type Reader struct {
	r      io.Reader
	header [HeaderBytes]byte
	failed bool
}

// NewReader returns a Reader on r.
func NewReader(r io.Reader) *Reader { return &Reader{r: r} }

// ReadFrame returns the next payload. It returns io.EOF only when the stream
// ends exactly on a frame boundary. It never allocates more than
// MaxFrameBytes for one frame, and it checks the length before it reads the
// payload.
func (fr *Reader) ReadFrame() ([]byte, error) {
	if fr.failed {
		return nil, ErrReaderFailed
	}
	payload, err := readFrame(fr.r, fr.header[:])
	if err != nil && err != io.EOF {
		fr.failed = true
	}
	return payload, err
}

func readFrame(r io.Reader, header []byte) ([]byte, error) {
	n, err := io.ReadFull(r, header)
	switch {
	case err == io.EOF && n == 0:
		return nil, io.EOF
	case err == io.ErrUnexpectedEOF:
		return nil, ErrTruncated
	case err != nil:
		return nil, fmt.Errorf("wire: read frame header: %w", err)
	}
	size := binary.BigEndian.Uint32(header)
	if size == 0 {
		return nil, ErrEmptyFrame
	}
	if size > MaxFrameBytes {
		return nil, ErrFrameTooLarge
	}
	payload := make([]byte, size)
	if _, err := io.ReadFull(r, payload); err != nil {
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			return nil, ErrTruncated
		}
		return nil, fmt.Errorf("wire: read frame payload: %w", err)
	}
	return payload, nil
}

// Writer writes frames to one stream. It is safe for concurrent use: each
// frame goes out in one Write call under a lock, so two senders never
// interleave their bytes.
type Writer struct {
	mu sync.Mutex
	w  io.Writer
}

// NewWriter returns a Writer on w.
func NewWriter(w io.Writer) *Writer { return &Writer{w: w} }

// WriteFrame writes one frame. It refuses an empty or oversized payload.
func (fw *Writer) WriteFrame(payload []byte) error {
	buf, err := AppendFrame(nil, payload)
	if err != nil {
		return err
	}
	fw.mu.Lock()
	defer fw.mu.Unlock()
	_, err = fw.w.Write(buf)
	wipe(buf)
	if err != nil {
		return fmt.Errorf("wire: write frame: %w", err)
	}
	return nil
}

// AppendFrame appends the length prefix and payload to dst.
func AppendFrame(dst, payload []byte) ([]byte, error) {
	if len(payload) == 0 {
		return dst, ErrEmptyFrame
	}
	if len(payload) > MaxFrameBytes {
		return dst, ErrFrameTooLarge
	}
	dst = binary.BigEndian.AppendUint32(dst, uint32(len(payload)))
	return append(dst, payload...), nil
}

func wipe(b []byte) {
	for i := range b {
		b[i] = 0
	}
}
