package httpcanon

import (
	"bufio"
	"errors"
	"io"
)

// chunkedReader decodes a chunked body (RFC 9112, 7.1). Each Read returns
// what has arrived of the current chunk without waiting for the rest, so a
// stream of server-sent events passes as it comes.
type chunkedReader struct {
	br       *bufio.Reader
	max      int64
	total    int64
	left     int64
	needCRLF bool
	err      error
}

// NewChunkedReader decodes a chunked body from br. maxBody bounds the
// decoded size, or is NoLimit. It refuses, with ReasonBadChunk: a size that
// is empty, not hex, longer than MaxChunkSizeDigits, or followed by a chunk
// extension or white space; a line that does not end in CR LF; and data not
// followed by CR LF. Trailers are read under MaxTrailerBytes with the header
// rules and dropped.
func NewChunkedReader(br *bufio.Reader, maxBody int64) io.Reader {
	return &chunkedReader{br: br, max: maxBody}
}

func (c *chunkedReader) Read(p []byte) (int, error) {
	if c.err != nil {
		return 0, c.err
	}
	if c.left == 0 {
		if err := c.next(); err != nil {
			c.err = err
			return 0, err
		}
	}
	if len(p) == 0 {
		return 0, nil
	}
	if int64(len(p)) > c.left {
		p = p[:c.left]
	}
	n, err := c.br.Read(p)
	c.left -= int64(n)
	if err != nil {
		if errors.Is(err, io.EOF) {
			err = refuse(ReasonTruncated, "inside a chunk")
		}
		c.err = err
		return n, err
	}
	return n, nil
}

// next reads the end of the previous chunk and the next size line. At the
// last chunk it reads the trailers and returns io.EOF.
func (c *chunkedReader) next() error {
	if c.needCRLF {
		var crlf [2]byte
		if _, err := io.ReadFull(c.br, crlf[:]); err != nil {
			return refuse(ReasonTruncated, "after a chunk")
		}
		if crlf != [2]byte{'\r', '\n'} {
			return refuse(ReasonBadChunk, "data not followed by CR LF")
		}
		c.needCRLF = false
	}
	line, err := readLine(c.br, MaxChunkLineBytes)
	switch {
	case errors.Is(err, io.EOF):
		return refuse(ReasonTruncated, "before a chunk")
	case errors.Is(err, errLineTooLong):
		return refuse(ReasonBadChunk, "size line too long")
	case err != nil:
		if r, ok := ReasonOf(err); ok && r != ReasonTruncated {
			return refuse(ReasonBadChunk, string(r))
		}
		return err
	}
	size, err := parseChunkSize(line)
	if err != nil {
		return err
	}
	if size == 0 {
		if _, err := readHeader(c.br, MaxTrailerBytes); err != nil {
			return err
		}
		return io.EOF
	}
	c.total += size
	if c.max != NoLimit && c.total > c.max {
		return refuse(ReasonBodyTooLarge, "")
	}
	c.left = size
	c.needCRLF = true
	return nil
}

// parseChunkSize reads 1 to MaxChunkSizeDigits hex digits and nothing else.
//
// Nothing else settles chunk extensions. They are refused: no client in scope
// sends them, and their quoting is a known source of parser differences.
func parseChunkSize(line []byte) (int64, error) {
	if len(line) == 0 {
		return 0, refuse(ReasonBadChunk, "empty size")
	}
	if len(line) > MaxChunkSizeDigits {
		return 0, refuse(ReasonBadChunk, "size too long")
	}
	var n int64
	for _, b := range line {
		var d byte
		switch {
		case b >= '0' && b <= '9':
			d = b - '0'
		case b >= 'a' && b <= 'f':
			d = b - 'a' + 10
		case b >= 'A' && b <= 'F':
			d = b - 'A' + 10
		default:
			return 0, refuse(ReasonBadChunk, "size is not hex")
		}
		n = n<<4 | int64(d)
	}
	return n, nil
}
