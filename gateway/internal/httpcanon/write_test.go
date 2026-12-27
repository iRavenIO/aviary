package httpcanon

import (
	"bytes"
	"reflect"
	"strings"
	"testing"
)

func TestWriteRequestExact(t *testing.T) {
	raw := "POST http://api.example.com/v1/x?q=1 HTTP/1.1\r\n" +
		"Host: API.example.com\r\n" +
		"Connection: close, x-hop\r\n" +
		"X-Hop: 1\r\n" +
		"TE: trailers\r\n" +
		"Accept: */*\r\n" +
		"Transfer-Encoding: chunked\r\n" +
		"\r\n" +
		"3\r\nabc\r\n2\r\nde\r\n0\r\nX-T: 1\r\n\r\n"
	r := mustRead(t, raw, Conn{Scheme: "http", ServerName: "api.example.com", Port: 80})
	var out bytes.Buffer
	if err := WriteRequest(&out, r); err != nil {
		t.Fatal(err)
	}
	want := "POST /v1/x?q=1 HTTP/1.1\r\n" +
		"host: api.example.com\r\n" +
		"accept: */*\r\n" +
		"transfer-encoding: chunked\r\n" +
		"\r\n" +
		"3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
	if out.String() != want {
		t.Fatalf("wrote\n%q\nwant\n%q", out.String(), want)
	}
}

// TestWriteRoundTrip reads what WriteRequest wrote with the same reader:
// the next hop sees exactly the checked request.
func TestWriteRoundTrip(t *testing.T) {
	raw := "PUT /up HTTP/1.1\r\n" + host +
		"Content-Length: 4\r\nX-A: 1\r\nX-A: 2\r\nCookie: a=b\r\n\r\nbody"
	r := mustRead(t, raw, tlsConn)
	var out bytes.Buffer
	if err := WriteRequest(&out, r); err != nil {
		t.Fatal(err)
	}
	again := mustRead(t, out.String(), tlsConn)
	if again.Target != r.Target || again.ContentLength != 4 || !reflect.DeepEqual(again.Header, r.Header) {
		t.Fatalf("round trip differs:\n%+v\n%+v", r, again)
	}
	if string(readAll(t, again.Body)) != "body" {
		t.Fatal("body")
	}
}

// TestWriteRefusesInjection covers a value set after the read, as the
// injector does for a credential: it can never add a line or a field.
func TestWriteRefusesInjection(t *testing.T) {
	base := func() *Request {
		return mustRead(t, "GET / HTTP/1.1\r\n"+host+"\r\n", tlsConn)
	}
	cases := []struct {
		name string
		edit func(*Request)
		want Reason
	}{
		{"CR LF in value", func(r *Request) {
			r.Header = append(r.Header, Field{Name: "x-api-key", Value: secretMarker + "\r\nHost: evil.example.net"})
		}, ReasonControlInValue},
		{"LF in value", func(r *Request) {
			r.Header = append(r.Header, Field{Name: "x-api-key", Value: "a\nb"})
		}, ReasonControlInValue},
		{"upper-case name", func(r *Request) { r.Header = append(r.Header, Field{Name: "X-Api-Key", Value: "a"}) }, ReasonBadHeaderName},
		{"name with colon", func(r *Request) { r.Header = append(r.Header, Field{Name: "a:b", Value: "a"}) }, ReasonBadHeaderName},
		{"second host", func(r *Request) { r.Header = append(r.Header, Field{Name: "host", Value: "evil.example.net"}) }, ReasonBadHeaderName},
		{"framing field", func(r *Request) {
			r.Header = append(r.Header, Field{Name: "transfer-encoding", Value: "chunked"})
		}, ReasonBadHeaderName},
		{"target with space", func(r *Request) { r.Target = "/ HTTP/1.1\r\nX: y" }, ReasonBadPath},
		{"target with dot dot", func(r *Request) { r.Target = "/a/../b" }, ReasonBadPath},
		{"CONNECT", func(r *Request) { r.Method = "CONNECT" }, ReasonBadMethod},
		{"method with space", func(r *Request) { r.Method = "GET /x" }, ReasonBadMethod},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := base()
			tc.edit(r)
			var out bytes.Buffer
			wantReason(t, WriteRequest(&out, r), tc.want)
			if out.Len() != 0 {
				t.Fatalf("wrote %d bytes before refusing", out.Len())
			}
		})
	}
}

func TestWriteShortBody(t *testing.T) {
	r := mustRead(t, "POST / HTTP/1.1\r\n"+host+"Content-Length: 3\r\n\r\nab", tlsConn)
	var out bytes.Buffer
	err := WriteRequest(&out, r)
	wantReason(t, err, ReasonTruncated)
	if !strings.HasSuffix(out.String(), "\r\n\r\nab") {
		t.Fatalf("%q", out.String())
	}
}
