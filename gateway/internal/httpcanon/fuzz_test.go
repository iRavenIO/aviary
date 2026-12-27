package httpcanon

import (
	"bufio"
	"bytes"
	"io"
	"reflect"
	"strings"
	"testing"
)

// FuzzReadRequest feeds arbitrary bytes to the HTTP/1.1 reader. A request
// it accepts must survive WriteRequest and a second read unchanged: the
// next hop sees exactly what was checked.
func FuzzReadRequest(f *testing.F) {
	for _, s := range []string{
		"GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
		"POST /v1/messages?x=1 HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 3\r\n\r\nabc",
		"POST / HTTP/1.1\r\nHost: api.example.com\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\nT: 1\r\n\r\n",
		"POST / HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 6\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nG",
		"POST / HTTP/1.1\r\nHost: api.example.com\r\nTransfer-Encoding : chunked\r\n\r\n",
		"GET https://api.example.com/x HTTP/1.1\r\nHost: api.example.com\r\n\r\n",
		"GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		"GET / HTTP/1.1\r\nHost: api.example.com\r\nX-A: a\r\n b\r\n\r\n",
	} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		r, err := ReadRequest(bufio.NewReader(bytes.NewReader(data)), tlsConn)
		if err != nil {
			return
		}
		body, err := io.ReadAll(r.Body)
		if err != nil {
			return
		}
		r.Body = bytes.NewReader(body)
		if r.ContentLength >= 0 && int64(len(body)) != r.ContentLength {
			t.Fatalf("body %d bytes, length %d", len(body), r.ContentLength)
		}
		var out bytes.Buffer
		if err := WriteRequest(&out, r); err != nil {
			t.Fatalf("accepted request does not write: %v", err)
		}
		again, err := ReadRequest(bufio.NewReader(&out), tlsConn)
		if err != nil {
			t.Fatalf("written request does not read: %v\n%q", err, out.String())
		}
		body2, err := io.ReadAll(again.Body)
		if err != nil {
			t.Fatalf("written body does not read: %v", err)
		}
		if again.Method != r.Method || again.Target != r.Target || again.Path != r.Path ||
			!reflect.DeepEqual(again.Header, r.Header) || !bytes.Equal(body, body2) ||
			(again.WebSocket == nil) != (r.WebSocket == nil) {
			t.Fatalf("round trip differs:\n%+v\n%+v", r, again)
		}
	})
}

// FuzzChunked feeds arbitrary bytes to the chunked decoder. What it
// decodes must re-encode and decode to the same bytes.
func FuzzChunked(f *testing.F) {
	for _, s := range []string{
		"5\r\nhello\r\n0\r\n\r\n",
		"a\r\n0123456789\r\n0\r\nX: y\r\n\r\n",
		"5;e\r\nhello\r\n0\r\n\r\n",
		"5\nhello\r\n0\r\n\r\n",
		"ffffffffffffffff\r\n",
	} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		got, err := io.ReadAll(NewChunkedReader(bufio.NewReader(bytes.NewReader(data)), 1<<20))
		if err != nil {
			return
		}
		var enc bytes.Buffer
		if err := writeChunked(&enc, bytes.NewReader(got)); err != nil {
			t.Fatal(err)
		}
		again, err := io.ReadAll(NewChunkedReader(bufio.NewReader(strings.NewReader(enc.String())), NoLimit))
		if err != nil || !bytes.Equal(got, again) {
			t.Fatalf("re-encode differs: %v", err)
		}
	})
}
