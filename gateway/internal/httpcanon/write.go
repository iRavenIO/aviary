package httpcanon

import (
	"bufio"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// flusher is the flush of a bufio.Writer or of a wrapper around a
// connection.
type flusher interface{ Flush() error }

func flush(w io.Writer) error {
	switch f := w.(type) {
	case flusher:
		return f.Flush()
	case http.Flusher:
		f.Flush()
	}
	return nil
}

// checkFields checks fields before they are written, so a value set after
// the read (the injector sets a credential) can never add a line.
func checkFields(h Header) error {
	for _, f := range h {
		if !isToken(f.Name) || f.Name != strings.ToLower(f.Name) {
			return refuse(ReasonBadHeaderName, "on write")
		}
		if !validValue(f.Value) {
			return refuse(ReasonControlInValue, "on write")
		}
		if hopByHop[f.Name] {
			return refuse(ReasonBadHeaderName, "hop-by-hop field on write")
		}
	}
	return nil
}

func writeFields(bw *bufio.Writer, h Header) {
	for _, f := range h {
		_, _ = bw.WriteString(f.Name)
		_, _ = bw.WriteString(": ")
		_, _ = bw.WriteString(f.Value)
		_, _ = bw.WriteString("\r\n")
	}
}

// WriteRequest writes the canonical request as HTTP/1.1 and then its body
// from r.Body, flushing w after each piece when it can flush. The head
// holds the request line with r.Target, one host field, the WebSocket
// handshake when r.WebSocket is set, r.Header, and one framing field:
// content-length for a known length, transfer-encoding: chunked for
// UnknownLength. Nothing of the original bytes is copied.
//
// For a known length above zero it reads the first bytes of the body
// before it writes anything, so a declared body with no bytes at all is
// refused with ReasonTruncated and nothing reaches w. A body cut later can
// only be found after the head is sent: any error returned after the first
// write leaves w expecting more bytes, and the caller must close the
// connection under w and never send another request on it.
func WriteRequest(w io.Writer, r *Request) error {
	if !validMethod(r.Method) || r.Method == "CONNECT" {
		return refuse(ReasonBadMethod, "on write")
	}
	if _, _, err := policy.CanonicalPath(r.Target); err != nil {
		return refuse(ReasonBadPath, err.Error())
	}
	if err := checkFields(r.Header); err != nil {
		return err
	}
	if r.WebSocket != nil && r.ContentLength != 0 {
		return refuse(ReasonBadWebSocket, "request has a body")
	}
	if r.ContentLength < UnknownLength {
		return refuse(ReasonBadCL, "on write")
	}
	first, err := firstBodyBytes(r.Body, r.ContentLength)
	if err != nil {
		return err
	}
	bw := bufio.NewWriter(w)
	// A bufio.Writer keeps its first error and Flush returns it, so the
	// writes before Flush need no check of their own.
	_, _ = bw.WriteString(r.Method + " " + r.Target + " HTTP/1.1\r\n")
	_, _ = bw.WriteString("host: " + r.Authority() + "\r\n")
	if ws := r.WebSocket; ws != nil {
		_, _ = bw.WriteString("connection: upgrade\r\nupgrade: websocket\r\n")
		writeFields(bw, Header{
			{Name: "sec-websocket-key", Value: ws.Key},
			{Name: "sec-websocket-version", Value: ws.Version},
		})
		if len(ws.Protocols) > 0 {
			writeFields(bw, Header{{Name: "sec-websocket-protocol", Value: strings.Join(ws.Protocols, ", ")}})
		}
	}
	writeFields(bw, r.Header)
	switch {
	case r.ContentLength == UnknownLength:
		_, _ = bw.WriteString("transfer-encoding: chunked\r\n")
	case r.ContentLength > 0 || r.BodyDeclared:
		_, _ = bw.WriteString("content-length: " + strconv.FormatInt(r.ContentLength, 10) + "\r\n")
	case r.ContentLength < 0:
		return refuse(ReasonBadCL, "on write")
	}
	_, _ = bw.WriteString("\r\n")
	_, _ = bw.Write(first)
	if err := bw.Flush(); err != nil {
		return err
	}
	if err := flush(w); err != nil {
		return err
	}
	return writeBody(w, r.Body, r.ContentLength-int64(len(first)))
}

// firstBodyBytes reads the first bytes of a body of known length n above
// zero, at most StreamBufferBytes, and refuses a body that has none. It
// returns nil for any other length.
func firstBodyBytes(body io.Reader, n int64) ([]byte, error) {
	if n <= 0 {
		return nil, nil
	}
	if body == nil {
		return nil, refuse(ReasonTruncated, "no body to write")
	}
	buf := make([]byte, min(n, StreamBufferBytes))
	k, err := io.ReadAtLeast(body, buf, 1)
	if k == 0 {
		if err == nil || errors.Is(err, io.EOF) {
			return nil, refuse(ReasonTruncated, "declared body has no bytes")
		}
		return nil, err
	}
	return buf[:k], nil
}

// writeBody writes exactly n bytes from body, or re-chunks body when n is
// UnknownLength.
func writeBody(w io.Writer, body io.Reader, n int64) error {
	if body == nil {
		if n > 0 {
			return refuse(ReasonTruncated, "no body to write")
		}
		if n == UnknownLength {
			return writeChunked(w, eofReader{})
		}
		return nil
	}
	if n == UnknownLength {
		return writeChunked(w, body)
	}
	copied, err := StreamBody(w, io.LimitReader(body, n))
	if err != nil {
		return err
	}
	if copied != n {
		return refuse(ReasonTruncated, "body shorter than its length")
	}
	return nil
}

type eofReader struct{}

func (eofReader) Read([]byte) (int, error) { return 0, io.EOF }

// writeChunked writes each read of body as one chunk and flushes it, then
// the last chunk with no trailers.
func writeChunked(w io.Writer, body io.Reader) error {
	buf := make([]byte, StreamBufferBytes)
	for {
		n, err := body.Read(buf)
		if n > 0 {
			chunk := make([]byte, 0, n+20)
			chunk = strconv.AppendInt(chunk, int64(n), 16)
			chunk = append(chunk, '\r', '\n')
			chunk = append(chunk, buf[:n]...)
			chunk = append(chunk, '\r', '\n')
			if _, werr := w.Write(chunk); werr != nil {
				return werr
			}
			if ferr := flush(w); ferr != nil {
				return ferr
			}
		}
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
	}
	if _, err := io.WriteString(w, "0\r\n\r\n"); err != nil {
		return err
	}
	return flush(w)
}

// StreamBody copies src to dst and flushes dst after every read, so an
// answer of server-sent events reaches the guest event by event and is
// never held whole. It returns the bytes copied.
func StreamBody(dst io.Writer, src io.Reader) (int64, error) {
	buf := make([]byte, StreamBufferBytes)
	var total int64
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return total, werr
			}
			total += int64(n)
			if ferr := flush(dst); ferr != nil {
				return total, ferr
			}
		}
		if errors.Is(err, io.EOF) {
			return total, nil
		}
		if err != nil {
			return total, err
		}
	}
}
