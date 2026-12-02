// Package sniff identifies a guest stream from its first bytes: a plain HTTP request, a TLS
// ClientHello with its server name, or other (survey G7; plan rulings G3, G6).
//
// Everything it reads is untrusted. It reads at most MaxPrefix bytes, waits at most Timeout, and
// refuses any ClientHello it cannot read exactly: split or oversized records, extra bytes, a
// missing or malformed server name, and encrypted ClientHello.
package sniff

import (
	"errors"
	"fmt"
	"io"
	"os"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/tlsmint"
)

// MaxRecordPayload is the largest TLS plaintext record (RFC 8446 5.1).
const MaxRecordPayload = 16384

// recordHeaderLength is the size of a TLS record header.
const recordHeaderLength = 5

// MaxPrefix is the most the sniffer reads: one full TLS record.
const MaxPrefix = recordHeaderLength + MaxRecordPayload

// Timeout bounds the wait for the first bytes. A stream where the server speaks first waits this
// long and is then "other" (amendment E). Spec is silent: starting value (G17).
const Timeout = 10 * time.Second

// maxMethodLength is the longest method in httpMethods.
const maxMethodLength = 7

// httpMethods are the request methods that mark a plain HTTP stream. CONNECT is here so the HTTP
// layer answers it with 400 (survey G9). Spec is silent on "PRI" (the HTTP/2 prior-knowledge
// preface); it is not here, so such a stream is "other" and is blocked (stricter reading).
var httpMethods = map[string]bool{
	"GET": true, "HEAD": true, "POST": true, "PUT": true, "DELETE": true,
	"OPTIONS": true, "PATCH": true, "TRACE": true, "CONNECT": true,
}

// Kind says what a stream is.
type Kind int

// Kinds of stream.
const (
	KindOther Kind = iota
	KindHTTP
	KindTLS
)

func (k Kind) String() string {
	switch k {
	case KindHTTP:
		return "http"
	case KindTLS:
		return "tls"
	default:
		return "other"
	}
}

// Errors. A TLS error comes with Kind TLS, so the caller can record it as a refused handshake.
var (
	ErrTimeout         = errors.New("sniff: no identifying bytes before the time limit")
	ErrShortStream     = errors.New("sniff: stream ended before it could be identified")
	ErrRecordVersion   = errors.New("sniff: TLS record has an unknown version")
	ErrRecordTooLarge  = errors.New("sniff: TLS record is larger than 16384 bytes")
	ErrRecordEmpty     = errors.New("sniff: TLS record is empty")
	ErrNotClientHello  = errors.New("sniff: first TLS message is not a ClientHello")
	ErrSplitRecord     = errors.New("sniff: ClientHello does not fit in one TLS record")
	ErrTrailingData    = errors.New("sniff: TLS record holds bytes after the ClientHello")
	ErrMalformed       = errors.New("sniff: ClientHello is malformed")
	ErrDuplicateExt    = errors.New("sniff: ClientHello repeats an extension")
	ErrNoSNI           = errors.New("sniff: ClientHello has no server name")
	ErrBadSNI          = errors.New("sniff: ClientHello server name is not a valid host name")
	ErrEncryptedHello  = errors.New("sniff: ClientHello is encrypted (ECH or ESNI)")
	ErrUnsupportedName = errors.New("sniff: ClientHello server name list is not exactly one host name")
)

// Result is what the sniffer found. Prefix holds every byte read; the caller replays it.
type Result struct {
	Kind       Kind
	ServerName string // TLS only: the SNI in canonical (lower-case) form.
	Prefix     []byte
}

// Conn is what Sniff needs from a stream.
type Conn interface {
	io.Reader
	SetReadDeadline(t time.Time) error
}

// Sniff reads the first bytes of c, at most MaxPrefix and for at most timeout (Timeout when
// zero), and identifies the stream. It clears the read deadline before it returns. On error the
// result still carries the kind found so far and the prefix read.
func Sniff(c Conn, timeout time.Duration) (Result, error) {
	if timeout <= 0 {
		timeout = Timeout
	}
	deadline := time.Now().Add(timeout)
	if err := c.SetReadDeadline(deadline); err != nil {
		return Result{}, fmt.Errorf("sniff: set deadline: %w", err)
	}
	defer func() { _ = c.SetReadDeadline(time.Time{}) }()

	buf := make([]byte, 0, MaxPrefix)
	for {
		kind, name, need, err := Classify(buf)
		if err != nil || need == 0 {
			return Result{Kind: kind, ServerName: name, Prefix: buf}, err
		}
		if time.Now().After(deadline) {
			// Also bounds a reader that returns no bytes and no error.
			return Result{Kind: kind, Prefix: buf}, ErrTimeout
		}
		if need > MaxPrefix {
			// Classify never asks for more; this keeps the bound even if it did.
			return Result{Kind: kind, Prefix: buf}, ErrRecordTooLarge
		}
		n, rerr := c.Read(buf[len(buf):need])
		buf = buf[:len(buf)+n]
		if rerr != nil && n == 0 {
			if errors.Is(rerr, os.ErrDeadlineExceeded) {
				return Result{Kind: kind, Prefix: buf}, ErrTimeout
			}
			if errors.Is(rerr, io.EOF) {
				return Result{Kind: kind, Prefix: buf}, ErrShortStream
			}
			return Result{Kind: kind, Prefix: buf}, rerr
		}
	}
}

// Classify identifies b, the first bytes of a stream. When it needs more bytes it returns need,
// the total length it wants (never more than MaxPrefix); otherwise need is 0. It never reads past
// len(b).
func Classify(b []byte) (kind Kind, serverName string, need int, err error) {
	if len(b) == 0 {
		return KindOther, "", 1, nil
	}
	switch {
	case b[0] == 0x16:
		return classifyTLS(b)
	case b[0] >= 'A' && b[0] <= 'Z':
		return classifyHTTP(b)
	default:
		return KindOther, "", 0, nil
	}
}

func classifyHTTP(b []byte) (Kind, string, int, error) {
	for i := 0; i < len(b) && i <= maxMethodLength; i++ {
		c := b[i]
		if c == ' ' {
			if httpMethods[string(b[:i])] {
				return KindHTTP, "", 0, nil
			}
			return KindOther, "", 0, nil
		}
		if c < 'A' || c > 'Z' {
			return KindOther, "", 0, nil
		}
	}
	if len(b) > maxMethodLength {
		return KindOther, "", 0, nil
	}
	return KindOther, "", len(b) + 1, nil
}

func classifyTLS(b []byte) (Kind, string, int, error) {
	if len(b) < recordHeaderLength {
		return KindTLS, "", recordHeaderLength, nil
	}
	// Record version: 0x0301 to 0x0303 (RFC 8446 5.1 allows 0x0301 for an initial ClientHello).
	if b[1] != 3 || b[2] < 1 || b[2] > 3 {
		return KindTLS, "", 0, ErrRecordVersion
	}
	length := int(b[3])<<8 | int(b[4])
	if length == 0 {
		return KindTLS, "", 0, ErrRecordEmpty
	}
	if length > MaxRecordPayload {
		return KindTLS, "", 0, ErrRecordTooLarge
	}
	if len(b) < recordHeaderLength+length {
		return KindTLS, "", recordHeaderLength + length, nil
	}
	name, err := parseClientHello(b[recordHeaderLength : recordHeaderLength+length])
	return KindTLS, name, 0, err
}

// reader is a bounds-checked cursor over one byte slice.
type reader struct {
	b  []byte
	ok bool
}

func (r *reader) u8() int {
	if !r.ok || len(r.b) < 1 {
		r.ok = false
		return 0
	}
	v := int(r.b[0])
	r.b = r.b[1:]
	return v
}

func (r *reader) u16() int {
	if !r.ok || len(r.b) < 2 {
		r.ok = false
		return 0
	}
	v := int(r.b[0])<<8 | int(r.b[1])
	r.b = r.b[2:]
	return v
}

func (r *reader) bytes(n int) []byte {
	if !r.ok || n < 0 || len(r.b) < n {
		r.ok = false
		return nil
	}
	v := r.b[:n]
	r.b = r.b[n:]
	return v
}

// Extension types (IANA TLS ExtensionType registry).
const (
	extServerName = 0x0000
)

// encryptedHelloExtensions are the ECH codepoints (RFC 9849 and its drafts) and the ESNI one.
var encryptedHelloExtensions = map[int]bool{
	0xfe0d: true, 0xfe0c: true, 0xfe0b: true, 0xfe0a: true, 0xfe09: true, 0xfe08: true,
	0xff02: true, 0xffce: true,
}

func parseClientHello(rec []byte) (string, error) {
	if len(rec) < 4 {
		return "", ErrSplitRecord
	}
	if rec[0] != 1 {
		return "", ErrNotClientHello
	}
	hsLen := int(rec[1])<<16 | int(rec[2])<<8 | int(rec[3])
	switch {
	case hsLen > len(rec)-4:
		return "", ErrSplitRecord
	case hsLen < len(rec)-4:
		return "", ErrTrailingData
	}
	r := &reader{b: rec[4:], ok: true}
	version := r.u16()
	r.bytes(32) // random
	sessionID := r.u8()
	if sessionID > 32 {
		return "", ErrMalformed
	}
	r.bytes(sessionID)
	suites := r.u16()
	if suites < 2 || suites%2 != 0 {
		return "", ErrMalformed
	}
	r.bytes(suites)
	compression := r.u8()
	if compression < 1 {
		return "", ErrMalformed
	}
	r.bytes(compression)
	if !r.ok || version>>8 != 3 {
		return "", ErrMalformed
	}
	if len(r.b) == 0 {
		return "", ErrNoSNI // no extensions at all
	}
	extLen := r.u16()
	if !r.ok || extLen != len(r.b) {
		return "", ErrMalformed
	}
	seen := make(map[int]bool)
	var name string
	haveName := false
	for len(r.b) > 0 {
		typ := r.u16()
		data := r.bytes(r.u16())
		if !r.ok {
			return "", ErrMalformed
		}
		if seen[typ] {
			return "", ErrDuplicateExt
		}
		seen[typ] = true
		if encryptedHelloExtensions[typ] {
			return "", ErrEncryptedHello
		}
		if typ == extServerName {
			n, err := parseServerName(data)
			if err != nil {
				return "", err
			}
			name, haveName = n, true
		}
	}
	if !haveName {
		return "", ErrNoSNI
	}
	return name, nil
}

// parseServerName reads the server_name extension (RFC 6066 3): a list that must hold exactly one
// entry, of type host_name.
func parseServerName(data []byte) (string, error) {
	r := &reader{b: data, ok: true}
	listLen := r.u16()
	if !r.ok || listLen != len(r.b) || listLen == 0 {
		return "", ErrUnsupportedName
	}
	nameType := r.u8()
	host := r.bytes(r.u16())
	if !r.ok || nameType != 0 || len(r.b) != 0 {
		return "", ErrUnsupportedName
	}
	canonical, err := tlsmint.CanonicalHostName(string(host))
	if err != nil {
		return "", fmt.Errorf("%w: %w", ErrBadSNI, err)
	}
	return canonical, nil
}
