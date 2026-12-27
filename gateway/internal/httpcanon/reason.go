package httpcanon

import (
	"errors"
	"net/http"
)

// Reason names why a request, an answer or a frame was refused. The values
// are stable: av-proxy puts them in the 400 body and in the record.
type Reason string

// Reasons for a request from the guest. Each one is a 400 answer.
const (
	ReasonBadRequestLine     Reason = "malformed request line"
	ReasonBadMethod          Reason = "invalid method token"
	ReasonConnect            Reason = "CONNECT is not allowed"
	ReasonBadTarget          Reason = "request target is not in origin or absolute form"
	ReasonAbsoluteMismatch   Reason = "absolute-form target names another scheme or host"
	ReasonBadVersion         Reason = "HTTP version not supported"
	ReasonBareLF             Reason = "line ends in a bare LF"
	ReasonBareCR             Reason = "bare CR in a line"
	ReasonLineTooLong        Reason = "line over the length limit"
	ReasonHeaderTooLarge     Reason = "header block over the size limit"
	ReasonTooManyHeaders     Reason = "too many header fields"
	ReasonFolding            Reason = "obsolete line folding"
	ReasonSpaceBeforeColon   Reason = "white space before a header colon"
	ReasonBadHeaderName      Reason = "invalid header field name"
	ReasonControlInValue     Reason = "control character in a header value"
	ReasonNoHost             Reason = "no Host"
	ReasonMultipleHost       Reason = "more than one Host"
	ReasonBadHost            Reason = "invalid Host"
	ReasonHostMismatch       Reason = "Host differs from the TLS name or the target"
	ReasonCLAndTE            Reason = "both Content-Length and Transfer-Encoding"
	ReasonRepeatedCL         Reason = "repeated or differing Content-Length"
	ReasonBadCL              Reason = "invalid Content-Length"
	ReasonBadTE              Reason = "Transfer-Encoding other than a single chunked"
	ReasonBadChunk           Reason = "invalid chunk"
	ReasonBodyTooLarge       Reason = "body over the size limit"
	ReasonTruncated          Reason = "message ends early"
	ReasonBadPath            Reason = "path refused by the path rules"
	ReasonBadExpect          Reason = "Expect other than 100-continue"
	ReasonBadUpgrade         Reason = "upgrade other than WebSocket"
	ReasonBadWebSocket       Reason = "invalid WebSocket handshake"
	ReasonH2ConnectionHeader Reason = "connection-specific header in HTTP/2"
	ReasonH2Pseudo           Reason = "pseudo-header not allowed"
	ReasonBadConn            Reason = "connection facts from the caller are invalid"
)

// Reasons for an answer from an upstream server. Each one is a 502 answer
// to the guest.
const (
	ReasonBadStatusLine       Reason = "malformed status line"
	ReasonTooManyInterim      Reason = "too many 1xx answers"
	ReasonUnexpectedUpgrade   Reason = "101 answer to a request that did not ask for it"
	ReasonBadWebSocketAnswer  Reason = "invalid WebSocket handshake answer"
	ReasonBadWebSocketFrame   Reason = "invalid WebSocket frame"
	ReasonWebSocketFrameLarge Reason = "WebSocket frame over the size limit"
)

// Error is a refusal. Detail never holds a header value, a body byte or any
// other text from the stream, so a secret in a header never reaches a log or
// a record through an error.
type Error struct {
	Reason Reason
	// Detail is a fixed text from this package or the policy package.
	Detail string
	// Upstream is true when the bytes came from the upstream server.
	Upstream bool
}

func (e *Error) Error() string {
	s := "httpcanon: " + string(e.Reason)
	if e.Detail != "" {
		s += ": " + e.Detail
	}
	return s
}

// Status is the HTTP status the guest gets: 400 for its own request, 502
// for a bad upstream answer.
func (e *Error) Status() int {
	if e.Upstream {
		return http.StatusBadGateway
	}
	return http.StatusBadRequest
}

// ReasonOf returns the reason of a refusal made by this package.
func ReasonOf(err error) (Reason, bool) {
	var e *Error
	if errors.As(err, &e) {
		return e.Reason, true
	}
	return "", false
}

func refuse(r Reason, detail string) *Error {
	return &Error{Reason: r, Detail: detail}
}

// upstream marks a refusal as caused by upstream bytes.
func upstream(err error) error {
	var e *Error
	if errors.As(err, &e) {
		c := *e
		c.Upstream = true
		return &c
	}
	return err
}
