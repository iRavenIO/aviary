package httpcanon

import (
	"bufio"
	"errors"
	"io"
	"strconv"
	"strings"
)

// Response is an upstream answer in canonical form.
type Response struct {
	StatusCode int
	// Status is the reason phrase, checked for control characters.
	Status string
	// Header holds the end-to-end fields with lower-case names.
	Header Header
	// ContentLength is the declared length, or UnknownLength for a chunked
	// or close-delimited body.
	ContentLength int64
	// NoBody is true for an answer that has no body whatever its fields
	// say: to HEAD, 1xx, 204 and 304.
	NoBody bool
	// WebSocket is set for a checked 101 answer to a WebSocket request.
	// After it the stream carries frames: use RelayFrames.
	WebSocket *WebSocketAnswer
	// Body yields the body bytes as they arrive.
	Body io.Reader
}

// ReadResponse reads the answer to req from an upstream server. It skips
// up to MaxInterimResponses 1xx answers, accepts 101 only for a WebSocket
// request, and applies the header and framing rules of ReadRequest. A
// refusal has Upstream set and Status 502.
func ReadResponse(br *bufio.Reader, req *Request) (*Response, error) {
	for i := 0; ; i++ {
		resp, err := readResponse(br, req)
		if err != nil {
			if errors.Is(err, io.EOF) {
				err = refuse(ReasonTruncated, "no answer")
			}
			return nil, upstream(err)
		}
		if resp.StatusCode >= 200 || resp.StatusCode == 101 {
			return resp, nil
		}
		if i+1 >= MaxInterimResponses {
			return nil, &Error{Reason: ReasonTooManyInterim, Upstream: true}
		}
	}
}

func readResponse(br *bufio.Reader, req *Request) (*Response, error) {
	line, err := readLine(br, MaxRequestLineBytes)
	if errors.Is(err, errLineTooLong) {
		return nil, refuse(ReasonLineTooLong, "status line")
	}
	if err != nil {
		return nil, err
	}
	budget := MaxHeaderBlockBytes - len(line) - 2
	resp := &Response{}
	if err := resp.parseStatusLine(string(line)); err != nil {
		return nil, err
	}
	h, err := readHeader(br, budget)
	if err != nil {
		return nil, err
	}

	if resp.StatusCode == 101 {
		if req.WebSocket == nil {
			return nil, refuse(ReasonUnexpectedUpgrade, "")
		}
		ans, err := checkWebSocketAnswer(req.WebSocket, h)
		if err != nil {
			return nil, err
		}
		resp.WebSocket = ans
		resp.NoBody = true
		resp.Body = eofReader{}
		resp.Header = endToEnd(h, offerAnswerFields)
		return resp, nil
	}

	resp.NoBody = req.Method == "HEAD" || resp.StatusCode < 200 ||
		resp.StatusCode == 204 || resp.StatusCode == 304
	cl := h.Values("content-length")
	te := h.Values("transfer-encoding")
	if len(cl) > 0 && len(te) > 0 {
		return nil, refuse(ReasonCLAndTE, "")
	}
	resp.ContentLength = UnknownLength
	if len(cl) > 0 {
		n, err := parseContentLength(cl)
		if err != nil {
			return nil, err
		}
		resp.ContentLength = n
	}
	switch {
	case resp.NoBody:
		if len(te) > 0 {
			return nil, refuse(ReasonBadTE, "on an answer with no body")
		}
		resp.Body = eofReader{}
	case len(te) > 0:
		if err := checkChunked(te); err != nil {
			return nil, err
		}
		resp.Body = &upstreamReader{r: NewChunkedReader(br, NoLimit)}
	case len(cl) > 0:
		resp.Body = &upstreamReader{r: &exactReader{r: br, left: resp.ContentLength}}
	default:
		// No framing field: the body runs to the end of the stream (RFC
		// 9112, 6.3). It is passed on re-chunked.
		resp.Body = br
	}
	resp.Header = endToEnd(h, nil)
	return resp, nil
}

var offerAnswerFields = map[string]bool{
	"sec-websocket-accept":     true,
	"sec-websocket-protocol":   true,
	"sec-websocket-extensions": true,
}

// parseStatusLine reads "HTTP/1.1 200 OK". HTTP/1.0 is read too, since an
// upstream server may answer with it.
func (r *Response) parseStatusLine(line string) error {
	version, rest, ok := strings.Cut(line, " ")
	if !ok || (version != "HTTP/1.1" && version != "HTTP/1.0") {
		return refuse(ReasonBadStatusLine, "version")
	}
	code, phrase, _ := strings.Cut(rest, " ")
	if len(code) != 3 || code[0] < '1' || code[0] > '5' {
		return refuse(ReasonBadStatusLine, "status code")
	}
	n, err := strconv.Atoi(code)
	if err != nil || code[1] < '0' || code[1] > '9' || code[2] < '0' || code[2] > '9' {
		return refuse(ReasonBadStatusLine, "status code")
	}
	if !validValue(phrase) {
		return refuse(ReasonBadStatusLine, "reason phrase")
	}
	r.StatusCode = n
	r.Status = phrase
	return nil
}

// upstreamReader marks refusals inside an upstream body as upstream ones.
type upstreamReader struct{ r io.Reader }

func (u *upstreamReader) Read(p []byte) (int, error) {
	n, err := u.r.Read(p)
	if err != nil && !errors.Is(err, io.EOF) {
		err = upstream(err)
	}
	return n, err
}

// WriteResponse writes the answer to the guest as HTTP/1.1 and streams its
// body: with content-length when the length is known, re-chunked otherwise,
// flushing after every read so server-sent events pass at once.
func WriteResponse(w io.Writer, resp *Response) error {
	if resp.StatusCode < 100 || resp.StatusCode > 599 || !validValue(resp.Status) {
		return refuse(ReasonBadStatusLine, "on write")
	}
	if err := checkFields(resp.Header); err != nil {
		return err
	}
	bw := bufio.NewWriter(w)
	// A bufio.Writer keeps its first error and Flush returns it, so the
	// writes before Flush need no check of their own.
	_, _ = bw.WriteString("HTTP/1.1 " + strconv.Itoa(resp.StatusCode) + " " + resp.Status + "\r\n")
	if ws := resp.WebSocket; ws != nil {
		_, _ = bw.WriteString("connection: upgrade\r\nupgrade: websocket\r\n")
		writeFields(bw, Header{{Name: "sec-websocket-accept", Value: ws.Accept}})
		if ws.Protocol != "" {
			writeFields(bw, Header{{Name: "sec-websocket-protocol", Value: ws.Protocol}})
		}
	}
	writeFields(bw, resp.Header)
	n := resp.ContentLength
	switch {
	case resp.WebSocket != nil:
	case resp.NoBody:
		if n >= 0 && resp.StatusCode >= 200 && resp.StatusCode != 204 {
			_, _ = bw.WriteString("content-length: " + strconv.FormatInt(n, 10) + "\r\n")
		}
	case n >= 0:
		_, _ = bw.WriteString("content-length: " + strconv.FormatInt(n, 10) + "\r\n")
	default:
		_, _ = bw.WriteString("transfer-encoding: chunked\r\n")
	}
	_, _ = bw.WriteString("\r\n")
	if err := bw.Flush(); err != nil {
		return err
	}
	if err := flush(w); err != nil {
		return err
	}
	if resp.NoBody {
		return nil
	}
	return writeBody(w, resp.Body, n)
}
