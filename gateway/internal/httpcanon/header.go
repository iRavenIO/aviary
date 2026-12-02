package httpcanon

import (
	"bufio"
	"bytes"
	"errors"
	"io"
	"strings"
)

// Field is one header field. Name is in lower case, as HTTP/2 writes it and
// as the credential slots store it (review A-9). Value has no leading or
// trailing white space.
type Field struct {
	Name  string
	Value string
}

// Header is an ordered list of fields. Order is kept as received.
type Header []Field

// Values returns every value of the field with the given lower-case name.
func (h Header) Values(name string) []string {
	var out []string
	for _, f := range h {
		if f.Name == name {
			out = append(out, f.Value)
		}
	}
	return out
}

// Get returns the first value of the field and whether there was one.
func (h Header) Get(name string) (string, bool) {
	for _, f := range h {
		if f.Name == name {
			return f.Value, true
		}
	}
	return "", false
}

// isTchar reports whether c is a token character (RFC 9110, 5.6.2).
func isTchar(c byte) bool {
	switch {
	case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
		return true
	}
	return strings.IndexByte("!#$%&'*+-.^_`|~", c) >= 0
}

func isToken(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !isTchar(s[i]) {
			return false
		}
	}
	return true
}

// validValue reports whether a field value holds no control character.
// HTAB, visible ASCII and obs-text (0x80 and up) are allowed (RFC 9110,
// 5.5); NUL, CR, LF, other controls and DEL are not.
func validValue(v string) bool {
	for i := 0; i < len(v); i++ {
		c := v[i]
		if (c < 0x20 && c != '\t') || c == 0x7f {
			return false
		}
	}
	return true
}

var errLineTooLong = errors.New("line too long")

// readLine reads one line ending in CR LF, of at most max bytes including
// the CR LF, and returns it without the CR LF. It returns io.EOF only when
// the stream ends before the first byte of the line.
func readLine(br *bufio.Reader, max int) ([]byte, error) {
	var line []byte
	for {
		frag, err := br.ReadSlice('\n')
		if len(line)+len(frag) > max {
			return nil, errLineTooLong
		}
		line = append(line, frag...)
		if err == nil {
			break
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) {
			if len(line) == 0 {
				return nil, io.EOF
			}
			return nil, refuse(ReasonTruncated, "inside a line")
		}
		return nil, err
	}
	if len(line) < 2 || line[len(line)-2] != '\r' {
		return nil, refuse(ReasonBareLF, "")
	}
	line = line[:len(line)-2]
	if bytes.IndexByte(line, '\r') >= 0 {
		return nil, refuse(ReasonBareCR, "")
	}
	return line, nil
}

// parseField reads one header line.
func parseField(line []byte) (Field, error) {
	if line[0] == ' ' || line[0] == '\t' {
		return Field{}, refuse(ReasonFolding, "")
	}
	colon := bytes.IndexByte(line, ':')
	if colon < 0 {
		return Field{}, refuse(ReasonBadHeaderName, "no colon")
	}
	name := line[:colon]
	if len(name) == 0 {
		return Field{}, refuse(ReasonBadHeaderName, "empty name")
	}
	if last := name[len(name)-1]; last == ' ' || last == '\t' {
		return Field{}, refuse(ReasonSpaceBeforeColon, "")
	}
	for _, c := range name {
		if !isTchar(c) {
			return Field{}, refuse(ReasonBadHeaderName, "")
		}
	}
	value := string(bytes.Trim(line[colon+1:], " \t"))
	if !validValue(value) {
		return Field{}, refuse(ReasonControlInValue, "")
	}
	return Field{Name: strings.ToLower(string(name)), Value: value}, nil
}

// readHeader reads header lines up to the empty line. budget is the number
// of bytes the block may still use, including its empty line.
func readHeader(br *bufio.Reader, budget int) (Header, error) {
	var h Header
	for {
		max := min(MaxHeaderLineBytes, budget)
		line, err := readLine(br, max)
		if errors.Is(err, errLineTooLong) {
			if max < MaxHeaderLineBytes {
				return nil, refuse(ReasonHeaderTooLarge, "")
			}
			return nil, refuse(ReasonLineTooLong, "header line")
		}
		if errors.Is(err, io.EOF) {
			return nil, refuse(ReasonTruncated, "inside the header")
		}
		if err != nil {
			return nil, err
		}
		budget -= len(line) + 2
		if len(line) == 0 {
			return h, nil
		}
		if len(h) == MaxHeaderCount {
			return nil, refuse(ReasonTooManyHeaders, "")
		}
		f, err := parseField(line)
		if err != nil {
			return nil, err
		}
		h = append(h, f)
	}
}

// tokens splits comma-separated list values into lower-case elements,
// dropping empty elements (RFC 9110, 5.6.1).
func tokens(values []string) []string {
	var out []string
	for _, v := range values {
		for _, p := range strings.Split(v, ",") {
			p = strings.Trim(p, " \t")
			if p != "" {
				out = append(out, strings.ToLower(p))
			}
		}
	}
	return out
}

func hasToken(values []string, want string) bool {
	for _, t := range tokens(values) {
		if t == want {
			return true
		}
	}
	return false
}

// hopByHop are the fields that describe one connection and never pass to
// the next hop (RFC 9110, 7.6.1). Host and the framing fields are removed
// too, because the writer sets them from the checked values.
var hopByHop = map[string]bool{
	"connection":          true,
	"keep-alive":          true,
	"proxy-connection":    true,
	"proxy-authenticate":  true,
	"proxy-authorization": true,
	"te":                  true,
	"trailer":             true,
	"transfer-encoding":   true,
	"upgrade":             true,
	"host":                true,
	"content-length":      true,
	"expect":              true,
}

// endToEnd returns the fields that pass to the next hop: not hop-by-hop,
// not named by Connection, and not in extra.
func endToEnd(h Header, extra map[string]bool) Header {
	named := map[string]bool{}
	for _, t := range tokens(h.Values("connection")) {
		named[t] = true
	}
	out := Header{}
	for _, f := range h {
		if hopByHop[f.Name] || named[f.Name] || extra[f.Name] {
			continue
		}
		out = append(out, f)
	}
	return out
}
