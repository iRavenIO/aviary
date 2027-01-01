package streamread

import (
	"bytes"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"
)

// Limits of an opened body: it may grow to MaxOpenedRatio times what was sent. Below MinOpenedLimit the ratio does not
// count, because a short text can repeat itself. MaxZstdWindow is the largest window RFC 9659 allows for a zstd body.
const (
	MaxOpenedRatio = 200
	MinOpenedLimit = 1 << 20
	MaxZstdWindow  = 8 << 20
)

// Why a compressed body was not read.
var (
	ErrBodyRatio  = fmt.Errorf("it opens to more than %d times its size", MaxOpenedRatio)
	ErrBodyRest   = errors.New("bytes follow its end")
	ErrBodyBroken = errors.New("it cannot be opened")
	ErrBodyWindow = fmt.Errorf("its window is larger than %d MiB", MaxZstdWindow>>20)
)

// Coding returns the one content-encoding of a body that Open reads, or "" for a body that is sent as it is. values holds
// every content-encoding field. An error names what the gateway does not open.
func Coding(values []string) (string, error) {
	coding := ""
	for _, v := range values {
		for name := range strings.SplitSeq(v, ",") {
			name = strings.ToLower(strings.Trim(name, " \t"))
			switch {
			case name == "" || name == "identity":
			case coding != "":
				return "", errors.New("two encodings, one over the other")
			case name == "gzip" || name == "zstd" || name == "br":
				coding = name
			default:
				return "", fmt.Errorf("the encoding %q", name[:min(len(name), 32)])
			}
		}
	}
	return coding, nil
}

// Window returns the bytes of earlier text that Open keeps beside the body while it reads, or 0 when they do not count: for
// a body without a window of its own, and for one that Open refuses at once.
func Window(coding string, sent []byte) int64 {
	switch coding {
	case "zstd":
		if window, err := zstdFrame(sent); err == nil {
			return window
		}
	case "br":
		if len(sent) > 0 {
			return brotliWindow(sent[0])
		}
	}
	return 0
}

// Open reads the body that was sent with a coding of [Coding]. The reader fails where another program could read something
// else: with a second member or frame or other bytes after the end, with a wrong checksum, or cut short. What came before
// an error is no body.
func Open(coding string, sent []byte) io.Reader {
	if coding == "" {
		return bytes.NewReader(sent)
	}
	return &openedBody{coding: coding, whole: sent, sent: bytes.NewReader(sent),
		limit: max(MinOpenedLimit, MaxOpenedRatio*int64(len(sent)))}
}

type openedBody struct {
	coding string
	whole  []byte
	sent   *bytes.Reader
	opened io.Reader
	limit  int64
	read   int64
	err    error
}

func (o *openedBody) Read(p []byte) (int, error) {
	if o.err != nil || len(p) == 0 {
		return 0, o.err
	}
	if o.opened == nil {
		if o.opened, o.err = o.reader(); o.err != nil {
			return 0, o.err
		}
	}
	n, err := o.opened.Read(p)
	o.read += int64(n)
	switch {
	case o.read > o.limit:
		n, o.err = 0, ErrBodyRatio
	case errors.Is(err, io.EOF) && o.sent.Len() > 0 || err != nil && err.Error() == brotliRest:
		o.err = ErrBodyRest
	case errors.Is(err, io.EOF):
		o.err = io.EOF
	case err != nil:
		o.err = ErrBodyBroken
	}
	return n, o.err
}

// brotliRest is the text of the library's error for bytes after the end; the error itself is not exported.
const brotliRest = "brotli: excessive input"

func (o *openedBody) reader() (io.Reader, error) {
	switch o.coding {
	case "gzip":
		gz, err := gzip.NewReader(o.sent)
		if err != nil {
			return nil, ErrBodyBroken
		}
		gz.Multistream(false)
		return gz, nil
	case "zstd":
		if _, err := zstdFrame(o.whole); err != nil {
			return nil, err
		}
		// One at a time and never from a buffer, so that no more than the window and a block is held.
		z, err := zstd.NewReader(o.sent, zstd.WithDecoderConcurrency(1), zstd.WithDecodeBuffersBelow(0),
			zstd.WithDecoderMaxWindow(MaxZstdWindow))
		if err != nil {
			return nil, ErrBodyBroken
		}
		return z, nil
	case "br":
		return brotli.NewReader(o.sent), nil
	}
	return nil, ErrBodyBroken
}

// zstdFrame walks over the blocks of sent and returns the window of its frame. sent must be one frame and nothing else: a
// zstd reader goes on with a second frame and passes over a skippable one, and another program may not.
func zstdFrame(sent []byte) (int64, error) {
	var h zstd.Header
	if err := h.Decode(sent); err != nil || h.Skippable {
		return 0, ErrBodyBroken
	}
	window := h.WindowSize
	if h.SingleSegment {
		window = h.FrameContentSize
	}
	if window > MaxZstdWindow {
		return 0, ErrBodyWindow
	}
	rest := sent[h.HeaderSize:]
	for last := false; !last; {
		if len(rest) < 3 {
			return 0, ErrBodyBroken
		}
		head := int(rest[0]) | int(rest[1])<<8 | int(rest[2])<<16
		size := head >> 3
		last = head&1 == 1
		switch head >> 1 & 3 {
		case 1: // one byte, repeated
			size = 1
		case 3: // reserved
			return 0, ErrBodyBroken
		}
		if len(rest) < 3+size {
			return 0, ErrBodyBroken
		}
		rest = rest[3+size:]
	}
	if h.HasCheckSum {
		if len(rest) < 4 {
			return 0, ErrBodyBroken
		}
		rest = rest[4:]
	}
	if len(rest) > 0 {
		return 0, ErrBodyRest
	}
	return int64(window), nil
}

// brotliWindow reads the window from the first byte of a brotli stream (RFC 7932, 9.1).
func brotliWindow(first byte) int64 {
	switch n, m := first>>1&7, first>>4&7; {
	case first&1 == 0:
		return 1 << 16
	case n != 0:
		return 1 << (17 + n)
	case m == 0:
		return 1 << 17
	case m == 1: // no window
		return 0
	default:
		return 1 << (8 + m)
	}
}
