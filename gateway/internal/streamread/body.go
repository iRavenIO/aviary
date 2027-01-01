package streamread

import (
	"bytes"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"strings"
)

// Limits of an opened body: it may grow to MaxOpenedRatio times what was sent. Below MinOpenedLimit the ratio does not
// count, because a short text can repeat itself.
const (
	MaxOpenedRatio = 200
	MinOpenedLimit = 1 << 20
)

// Why a compressed body was not read.
var (
	ErrBodyRatio  = fmt.Errorf("it opens to more than %d times its size", MaxOpenedRatio)
	ErrBodyRest   = errors.New("bytes follow its end")
	ErrBodyBroken = errors.New("it cannot be opened")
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
			case name == "gzip":
				coding = name
			default:
				return "", fmt.Errorf("the encoding %q", name[:min(len(name), 32)])
			}
		}
	}
	return coding, nil
}

// Open reads the body that was sent with a coding of [Coding]. The reader fails where another program could read something
// else: with a second member or other bytes after the end, with a wrong checksum, or cut short. What came before an error
// is no body.
func Open(coding string, sent []byte) io.Reader {
	if coding == "" {
		return bytes.NewReader(sent)
	}
	return &openedBody{sent: bytes.NewReader(sent), limit: max(MinOpenedLimit, MaxOpenedRatio*int64(len(sent)))}
}

type openedBody struct {
	sent  *bytes.Reader
	gz    *gzip.Reader
	limit int64
	read  int64
	err   error
}

func (o *openedBody) Read(p []byte) (int, error) {
	if o.err != nil || len(p) == 0 {
		return 0, o.err
	}
	if o.gz == nil {
		gz, err := gzip.NewReader(o.sent)
		if err != nil {
			o.err = ErrBodyBroken
			return 0, o.err
		}
		gz.Multistream(false)
		o.gz = gz
	}
	n, err := o.gz.Read(p)
	o.read += int64(n)
	switch {
	case o.read > o.limit:
		n, o.err = 0, ErrBodyRatio
	case errors.Is(err, io.EOF) && o.sent.Len() > 0:
		o.err = ErrBodyRest
	case errors.Is(err, io.EOF):
		o.err = io.EOF
	case err != nil:
		o.err = ErrBodyBroken
	}
	return n, o.err
}
