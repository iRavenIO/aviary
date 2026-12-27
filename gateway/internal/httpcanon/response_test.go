package httpcanon

import (
	"bufio"
	"bytes"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

func getReq(t *testing.T) *Request {
	t.Helper()
	return mustRead(t, "GET / HTTP/1.1\r\n"+host+"\r\n", tlsConn)
}

func TestReadResponse(t *testing.T) {
	req := getReq(t)
	resp, err := ReadResponse(reader("HTTP/1.1 100 Continue\r\n\r\n"+
		"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: x-hop\r\nX-Hop: 1\r\nX-Keep: 1\r\n\r\nhi"), req)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != 200 || resp.ContentLength != 2 || len(resp.Header) != 1 || resp.Header[0].Name != "x-keep" {
		t.Fatalf("%+v", resp)
	}
	if string(readAll(t, resp.Body)) != "hi" {
		t.Fatal("body")
	}

	resp, err = ReadResponse(reader("HTTP/1.0 200 OK\r\n\r\nto the end"), req)
	if err != nil || resp.ContentLength != UnknownLength || string(readAll(t, resp.Body)) != "to the end" {
		t.Fatalf("close-delimited: %v", err)
	}

	head := mustRead(t, "HEAD / HTTP/1.1\r\n"+host+"\r\n", tlsConn)
	resp, err = ReadResponse(reader("HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n"), head)
	if err != nil || !resp.NoBody || resp.ContentLength != 99 {
		t.Fatalf("HEAD: %v %+v", err, resp)
	}
	var out bytes.Buffer
	if err := WriteResponse(&out, resp); err != nil {
		t.Fatal(err)
	}
	if out.String() != "HTTP/1.1 200 OK\r\ncontent-length: 99\r\n\r\n" {
		t.Fatalf("%q", out.String())
	}
}

func TestResponseRefusals(t *testing.T) {
	interim := strings.Repeat("HTTP/1.1 103 Early Hints\r\n\r\n", MaxInterimResponses)
	cases := []struct {
		name string
		raw  string
		want Reason
	}{
		{"CL and TE", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n", ReasonCLAndTE},
		{"CL twice", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\n", ReasonRepeatedCL},
		{"TE gzip", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n", ReasonBadTE},
		{"TE on 204", "HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n", ReasonBadTE},
		{"bare LF", "HTTP/1.1 200 OK\nContent-Length: 0\r\n\r\n", ReasonBareLF},
		{"folding", "HTTP/1.1 200 OK\r\nX-A: a\r\n b\r\n\r\n", ReasonFolding},
		{"control", "HTTP/1.1 200 OK\r\nX-A: a\x00\r\n\r\n", ReasonControlInValue},
		{"version", "HTTP/2 200 OK\r\n\r\n", ReasonBadStatusLine},
		{"status letters", "HTTP/1.1 2x0 OK\r\n\r\n", ReasonBadStatusLine},
		{"status 600", "HTTP/1.1 600 OK\r\n\r\n", ReasonBadStatusLine},
		{"phrase control", "HTTP/1.1 200 O\x01K\r\n\r\n", ReasonBadStatusLine},
		{"101 not asked", "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n", ReasonUnexpectedUpgrade},
		{"too many interim", interim + "HTTP/1.1 200 OK\r\n\r\n", ReasonTooManyInterim},
		{"no answer", "", ReasonTruncated},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ReadResponse(reader(tc.raw), getReq(t))
			wantReason(t, err, tc.want)
			if e, ok := err.(*Error); !ok || !e.Upstream || e.Status() != http.StatusBadGateway {
				t.Fatalf("not marked upstream: %#v", err)
			}
		})
	}
	resp, err := ReadResponse(reader("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;x\r\nhello\r\n0\r\n\r\n"), getReq(t))
	if err != nil {
		t.Fatal(err)
	}
	err = readAllErr(resp.Body)
	wantReason(t, err, ReasonBadChunk)
	if e, ok := err.(*Error); !ok || !e.Upstream {
		t.Fatal("chunk refusal in an answer not marked upstream")
	}
}

// TestServerSentEventsStream passes a chunked event stream from an
// upstream pipe to a guest pipe and checks that each event reaches the
// guest before the next one is sent.
func TestServerSentEventsStream(t *testing.T) {
	upGuestSide, upServer := net.Pipe()
	guestProxy, guestClient := net.Pipe()
	defer func() { _ = upGuestSide.Close() }()
	defer func() { _ = upServer.Close() }()
	defer func() { _ = guestProxy.Close() }()
	defer func() { _ = guestClient.Close() }()

	req := getReq(t)
	done := make(chan error, 1)
	go func() {
		resp, err := ReadResponse(bufio.NewReader(upGuestSide), req)
		if err != nil {
			done <- err
			return
		}
		done <- WriteResponse(guestProxy, resp)
	}()

	next := make(chan struct{})
	go func() {
		_, _ = io.WriteString(upServer, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
		_, _ = io.WriteString(upServer, "d\r\ndata: first\n\n\r\n")
		<-next
		_, _ = io.WriteString(upServer, "e\r\ndata: second\n\n\r\n0\r\n\r\n")
	}()

	gr := bufio.NewReader(guestClient)
	deadline := time.Now().Add(5 * time.Second)
	_ = guestClient.SetReadDeadline(deadline)
	var seen strings.Builder
	for !strings.Contains(seen.String(), "data: first\n\n") {
		b, err := gr.ReadByte()
		if err != nil {
			t.Fatalf("first event not passed before the second was sent: %v; got %q", err, seen.String())
		}
		seen.WriteByte(b)
	}
	if !strings.Contains(seen.String(), "transfer-encoding: chunked") {
		t.Fatalf("head %q", seen.String())
	}
	close(next)
	rest := make([]byte, 0, 64)
	for !strings.HasSuffix(string(rest), "0\r\n\r\n") {
		b, err := gr.ReadByte()
		if err != nil {
			t.Fatalf("rest: %v %q", err, rest)
		}
		rest = append(rest, b)
	}
	if !strings.Contains(string(rest), "data: second") {
		t.Fatalf("rest %q", rest)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}
