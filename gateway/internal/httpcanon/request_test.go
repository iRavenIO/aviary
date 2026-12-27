package httpcanon

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/policy"
)

func TestReadRequestCanonical(t *testing.T) {
	raw := "POST /v1/messages?beta=true HTTP/1.1\r\n" +
		"Host: API.Example.com.\r\n" +
		"Connection: keep-alive, x-drop-me\r\n" +
		"X-Drop-Me: gone\r\n" +
		"Keep-Alive: timeout=5\r\n" +
		"Proxy-Authorization: Basic Zm9vOmJhcg==\r\n" +
		"x-api-key:   " + secretMarker + "  \r\n" +
		"Content-Length: 5\r\n" +
		"\r\nhelloNEXT"
	br := reader(raw)
	r, err := ReadRequest(br, tlsConn)
	if err != nil {
		t.Fatal(err)
	}
	if r.Method != "POST" || r.Host != "api.example.com" || r.Port != 443 || r.Scheme != "https" {
		t.Fatalf("got %+v", r)
	}
	if r.Target != "/v1/messages?beta=true" || r.Path != "/v1/messages" || r.Query != "beta=true" {
		t.Fatalf("target %q path %q query %q", r.Target, r.Path, r.Query)
	}
	want := Header{{Name: "x-api-key", Value: secretMarker}}
	if len(r.Header) != 1 || r.Header[0] != want[0] {
		t.Fatalf("header %v; want %v", r.Header, want)
	}
	if string(readAll(t, r.Body)) != "hello" {
		t.Fatal("body")
	}
	rest, _ := br.Peek(4)
	if string(rest) != "NEXT" {
		t.Fatalf("body read past its length: %q", rest)
	}
	p := r.Policy()
	if p.Path != "/v1/messages?beta=true" || p.Host != "api.example.com" || p.BodyBytes != 5 || p.WebSocket {
		t.Fatalf("policy request %+v", p)
	}
	if d := policy.Decide(policy.Policy{Mode: policy.ModeOpen}, p); !d.Allowed {
		t.Fatalf("policy refused the canonical request: %+v", d)
	}
}

// An encoded slash is read, stays as sent in the target the
// next hop gets, and shows in the canonical path.
func TestReadRequestEncodedSlash(t *testing.T) {
	for _, target := range []string{"/@jest%2fcore", "/@jest%2Fcore?x=%2f"} {
		r := mustRead(t, "GET "+target+" HTTP/1.1\r\nHost: api.example.com\r\n\r\n", tlsConn)
		if r.Target != target || r.Path != "/@jest%2Fcore" || r.Policy().Path != target {
			t.Fatalf("target %q path %q", r.Target, r.Path)
		}
		var out strings.Builder
		if err := WriteRequest(&out, r); err != nil {
			t.Fatal(err)
		}
		if !strings.HasPrefix(out.String(), "GET "+target+" HTTP/1.1\r\n") {
			t.Fatalf("wrote %q", out.String())
		}
	}
}

func TestReadRequestAbsoluteAndPorts(t *testing.T) {
	c := Conn{Scheme: "http", ServerName: "dl.example.org", Port: 8080}
	r := mustRead(t, "GET http://dl.example.org:8080?x=1 HTTP/1.1\r\nHost: dl.example.org:8080\r\n\r\n", c)
	if r.Target != "/?x=1" || r.Authority() != "dl.example.org:8080" {
		t.Fatalf("target %q authority %q", r.Target, r.Authority())
	}
	v6 := Conn{Scheme: "https", ServerName: "2001:db8::1", Port: 443}
	r = mustRead(t, "GET / HTTP/1.1\r\nHost: [2001:DB8::1]\r\n\r\n", v6)
	if r.Host != "2001:db8::1" || r.Authority() != "[2001:db8::1]" || r.Policy().Host != "[2001:db8::1]" {
		t.Fatalf("v6 host %q authority %q", r.Host, r.Authority())
	}
}

func TestReadRequestPipelined(t *testing.T) {
	br := reader("GET /a HTTP/1.1\r\nHost: api.example.com\r\n\r\n" +
		"POST /b HTTP/1.1\r\nHost: api.example.com\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n")
	r1, err := ReadRequest(br, tlsConn)
	if err != nil || r1.Target != "/a" || r1.ContentLength != 0 {
		t.Fatalf("first: %v %+v", err, r1)
	}
	if len(readAll(t, r1.Body)) != 0 {
		t.Fatal("GET has a body")
	}
	r2, err := ReadRequest(br, tlsConn)
	if err != nil || r2.Target != "/b" || r2.ContentLength != UnknownLength {
		t.Fatalf("second: %v %+v", err, r2)
	}
	if string(readAll(t, r2.Body)) != "abc" {
		t.Fatal("chunked body")
	}
	if _, err := ReadRequest(br, tlsConn); err == nil || err.Error() != "EOF" {
		t.Fatalf("clean end: %v", err)
	}
}

const host = "Host: api.example.com\r\n"

// TestRefusals holds one case for every refusal of ReadRequest, including
// the classic smuggling pairs.
func TestRefusals(t *testing.T) {
	long := strings.Repeat("a", MaxHeaderLineBytes)
	big := ""
	for i := 0; i < 20; i++ {
		big += "x-big-" + string(rune('a'+i)) + ": " + strings.Repeat("b", 4000) + "\r\n"
	}
	many := ""
	for i := 0; i <= MaxHeaderCount; i++ {
		many += "x-n: 1\r\n"
	}
	ws := "GET /ws HTTP/1.1\r\n" + host + "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
		"Sec-WebSocket-Version: 13\r\n"
	key := "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

	cases := []struct {
		name string
		raw  string
		want Reason
	}{
		// Smuggling: CL.TE, TE.CL and TE.TE with an obfuscated chunked.
		{"CL.TE", "POST / HTTP/1.1\r\n" + host + "Content-Length: 6\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nG", ReasonCLAndTE},
		{"TE.CL", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: chunked\r\nContent-Length: 4\r\n\r\n5c\r\nGPOST / HTTP/1.1\r\n", ReasonCLAndTE},
		{"TE.TE two fields", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: chunked\r\nTransfer-Encoding: x\r\n\r\n", ReasonBadTE},
		{"TE.TE xchunked", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: xchunked\r\n\r\n", ReasonBadTE},
		{"TE.TE capital", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: Chunked\r\n\r\n", ReasonBadTE},
		{"TE.TE list", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: chunked, identity\r\n\r\n", ReasonBadTE},
		{"TE.TE gzip first", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: gzip, chunked\r\n\r\n", ReasonBadTE},
		{"TE.TE quoted", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: \"chunked\"\r\n\r\n", ReasonBadTE},
		{"TE.TE space before colon", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding : chunked\r\n\r\n", ReasonSpaceBeforeColon},
		{"TE.TE tab before colon", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding\t: chunked\r\n\r\n", ReasonSpaceBeforeColon},
		{"TE.TE vertical tab", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: chunked\x0b\r\n\r\n", ReasonControlInValue},
		{"TE.TE folded", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding:\r\n chunked\r\n\r\n", ReasonFolding},
		{"TE.TE bare LF", "POST / HTTP/1.1\r\n" + host + "Transfer-Encoding: chunked\n\r\n", ReasonBareLF},
		{"TE.TE name with space", "POST / HTTP/1.1\r\n" + host + "Transfer Encoding: chunked\r\n\r\n", ReasonBadHeaderName},

		// Content-Length.
		{"CL repeated same", "POST / HTTP/1.1\r\n" + host + "Content-Length: 5\r\nContent-Length: 5\r\n\r\nhello", ReasonRepeatedCL},
		{"CL differing", "POST / HTTP/1.1\r\n" + host + "Content-Length: 5\r\nContent-Length: 6\r\n\r\nhello", ReasonRepeatedCL},
		{"CL list", "POST / HTTP/1.1\r\n" + host + "Content-Length: 5, 5\r\n\r\nhello", ReasonRepeatedCL},
		{"CL plus sign", "POST / HTTP/1.1\r\n" + host + "Content-Length: +5\r\n\r\nhello", ReasonBadCL},
		{"CL negative", "POST / HTTP/1.1\r\n" + host + "Content-Length: -1\r\n\r\n", ReasonBadCL},
		{"CL hex", "POST / HTTP/1.1\r\n" + host + "Content-Length: 0x5\r\n\r\n", ReasonBadCL},
		{"CL empty", "POST / HTTP/1.1\r\n" + host + "Content-Length:\r\n\r\n", ReasonBadCL},
		{"CL too long", "POST / HTTP/1.1\r\n" + host + "Content-Length: 9999999999999999999\r\n\r\n", ReasonBadCL},

		// Line endings and characters.
		{"bare LF request line", "GET / HTTP/1.1\n" + host + "\r\n", ReasonBareLF},
		{"bare LF header", "GET / HTTP/1.1\r\nHost: api.example.com\n\r\n", ReasonBareLF},
		{"bare LF end", "GET / HTTP/1.1\r\n" + host + "\n", ReasonBareLF},
		{"bare CR value", "GET / HTTP/1.1\r\n" + host + "X-A: a\rb\r\n\r\n", ReasonBareCR},
		{"bare CR request line", "GET /\r HTTP/1.1\r\n" + host + "\r\n", ReasonBareCR},
		{"NUL in value", "GET / HTTP/1.1\r\n" + host + "X-A: " + secretMarker + "\x00\r\n\r\n", ReasonControlInValue},
		{"control in value", "GET / HTTP/1.1\r\n" + host + "Authorization: Bearer " + secretMarker + "\x01\r\n\r\n", ReasonControlInValue},
		{"DEL in value", "GET / HTTP/1.1\r\n" + host + "X-A: a\x7f\r\n\r\n", ReasonControlInValue},
		{"folding", "GET / HTTP/1.1\r\n" + host + "X-A: a\r\n\tb\r\n\r\n", ReasonFolding},
		{"folding first line", "GET / HTTP/1.1\r\n Host: api.example.com\r\n\r\n", ReasonFolding},
		{"no colon", "GET / HTTP/1.1\r\n" + host + "X-A\r\n\r\n", ReasonBadHeaderName},
		{"empty name", "GET / HTTP/1.1\r\n" + host + ": a\r\n\r\n", ReasonBadHeaderName},
		{"bad name char", "GET / HTTP/1.1\r\n" + host + "X(A): a\r\n\r\n", ReasonBadHeaderName},

		// Limits.
		{"header line too long", "GET / HTTP/1.1\r\n" + host + "X-A: " + long + "\r\n\r\n", ReasonLineTooLong},
		{"request line too long", "GET /" + strings.Repeat("a", MaxRequestLineBytes) + " HTTP/1.1\r\n" + host + "\r\n", ReasonLineTooLong},
		{"header block too large", "GET / HTTP/1.1\r\n" + host + big + "\r\n", ReasonHeaderTooLarge},
		{"too many headers", "GET / HTTP/1.1\r\n" + host + many + "\r\n", ReasonTooManyHeaders},

		// Host.
		{"no Host", "GET / HTTP/1.1\r\n\r\n", ReasonNoHost},
		{"two Host", "GET / HTTP/1.1\r\n" + host + host + "\r\n", ReasonMultipleHost},
		{"two Host differing", "GET / HTTP/1.1\r\n" + host + "Host: evil.example.net\r\n\r\n", ReasonMultipleHost},
		{"Host differs from TLS name", "GET / HTTP/1.1\r\nHost: evil.example.net\r\n\r\n", ReasonHostMismatch},
		{"Host port differs", "GET / HTTP/1.1\r\nHost: api.example.com:8443\r\n\r\n", ReasonHostMismatch},
		{"Host suffix trick", "GET / HTTP/1.1\r\nHost: api.example.com.evil.net\r\n\r\n", ReasonHostMismatch},
		{"Host userinfo", "GET / HTTP/1.1\r\nHost: user@api.example.com\r\n\r\n", ReasonBadHost},
		{"Host empty port", "GET / HTTP/1.1\r\nHost: api.example.com:\r\n\r\n", ReasonBadHost},
		{"Host port sign", "GET / HTTP/1.1\r\nHost: api.example.com:+443\r\n\r\n", ReasonBadHost},
		{"Host empty", "GET / HTTP/1.1\r\nHost:\r\n\r\n", ReasonBadHost},
		{"Host numeric trick", "GET / HTTP/1.1\r\nHost: 2130706433\r\n\r\n", ReasonBadHost},

		// Request line and target.
		{"absolute other host", "GET https://evil.example.net/ HTTP/1.1\r\n" + host + "\r\n", ReasonAbsoluteMismatch},
		{"absolute other scheme", "GET http://api.example.com/ HTTP/1.1\r\n" + host + "\r\n", ReasonAbsoluteMismatch},
		{"absolute userinfo", "GET https://evil@api.example.com/ HTTP/1.1\r\n" + host + "\r\n", ReasonAbsoluteMismatch},
		{"absolute Host differs", "GET https://api.example.com/ HTTP/1.1\r\nHost: evil.example.net\r\n\r\n", ReasonAbsoluteMismatch},
		{"absolute other port", "GET https://api.example.com:444/ HTTP/1.1\r\n" + host + "\r\n", ReasonAbsoluteMismatch},
		{"asterisk form", "OPTIONS * HTTP/1.1\r\n" + host + "\r\n", ReasonBadTarget},
		{"authority form", "GET api.example.com:443 HTTP/1.1\r\n" + host + "\r\n", ReasonBadTarget},
		{"ftp target", "GET ftp://api.example.com/ HTTP/1.1\r\n" + host + "\r\n", ReasonBadTarget},
		{"CONNECT", "CONNECT api.example.com:443 HTTP/1.1\r\n" + host + "\r\n", ReasonConnect},
		{"method lower case", "get / HTTP/1.1\r\n" + host + "\r\n", ReasonBadMethod},
		{"method symbol", "G@T / HTTP/1.1\r\n" + host + "\r\n", ReasonBadMethod},
		{"method too long", strings.Repeat("A", MaxMethodBytes+1) + " / HTTP/1.1\r\n" + host + "\r\n", ReasonBadMethod},
		{"empty method", " / HTTP/1.1\r\n" + host + "\r\n", ReasonBadMethod},
		{"double space", "GET  / HTTP/1.1\r\n" + host + "\r\n", ReasonBadRequestLine},
		{"no version", "GET /\r\n" + host + "\r\n", ReasonBadRequestLine},
		{"HTTP/1.0", "GET / HTTP/1.0\r\n" + host + "\r\n", ReasonBadVersion},
		{"HTTP/2.0", "GET / HTTP/2.0\r\n" + host + "\r\n", ReasonBadVersion},
		{"leading empty line", "\r\nGET / HTTP/1.1\r\n" + host + "\r\n", ReasonBadRequestLine},

		// Path rules of the policy.
		{"dot dot", "GET /a/../b HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded dot dot", "GET /%2e%2e/b HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"double slash", "GET //b HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"semicolon", "GET /a;b HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded slash and dot dot", "GET /a%2f..%2Fb HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded slash and encoded dot dot", "GET /a%2F%2e%2E%2fb HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded slash first", "GET /%2fa HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded slash last", "GET /a%2f HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"two encoded slashes", "GET /a%2f%2Fb HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"double encoded slash", "GET /a%252fb HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded backslash", "GET /a%5cb HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"encoded backslash, capital", "GET /a%5Cb HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"fragment", "GET /a#b HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},
		{"non-ASCII target", "GET /\xc3\xa9 HTTP/1.1\r\n" + host + "\r\n", ReasonBadPath},

		// Expect and upgrades.
		{"Expect other", "POST / HTTP/1.1\r\n" + host + "Expect: 200-ok\r\nContent-Length: 0\r\n\r\n", ReasonBadExpect},
		{"upgrade h2c", "GET / HTTP/1.1\r\n" + host + "Upgrade: h2c\r\nConnection: Upgrade, HTTP2-Settings\r\n\r\n", ReasonBadUpgrade},
		{"upgrade two", "GET / HTTP/1.1\r\n" + host + "Upgrade: websocket\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n", ReasonBadUpgrade},
		{"connection upgrade alone", "GET / HTTP/1.1\r\n" + host + "Connection: Upgrade\r\n\r\n", ReasonBadUpgrade},
		{"ws without Connection", "GET /ws HTTP/1.1\r\n" + host + "Upgrade: websocket\r\n" + key + "Sec-WebSocket-Version: 13\r\n\r\n", ReasonBadWebSocket},
		{"ws POST", strings.Replace(ws, "GET", "POST", 1) + key + "\r\n", ReasonBadWebSocket},
		{"ws body", ws + key + "Content-Length: 0\r\n\r\n", ReasonBadWebSocket},
		{"ws no key", ws + "\r\n", ReasonBadWebSocket},
		{"ws short key", ws + "Sec-WebSocket-Key: c2hvcnQ=\r\n\r\n", ReasonBadWebSocket},
		{"ws two keys", ws + key + key + "\r\n", ReasonBadWebSocket},
		{"ws version 8", strings.Replace(ws, "Version: 13", "Version: 8", 1) + key + "\r\n", ReasonBadWebSocket},
		{"ws bad protocol", ws + key + "Sec-WebSocket-Protocol: a b\r\n\r\n", ReasonBadWebSocket},

		// End of stream.
		{"truncated header", "GET / HTTP/1.1\r\n" + host, ReasonTruncated},
		{"truncated line", "GET / HTTP/1.1\r\nHost: api.exa", ReasonTruncated},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := readOne(t, tc.raw, tlsConn)
			wantReason(t, err, tc.want)
		})
	}
}

func TestConnFacts(t *testing.T) {
	raw := "GET / HTTP/1.1\r\n" + host + "\r\n"
	for name, c := range map[string]Conn{
		"no server name": {Scheme: "https", Port: 443},
		"bad scheme":     {Scheme: "ftp", ServerName: "api.example.com", Port: 443},
		"port zero":      {Scheme: "https", ServerName: "api.example.com", Port: 0},
		"bad name":       {Scheme: "https", ServerName: "a..b", Port: 443},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := readOne(t, raw, c)
			wantReason(t, err, ReasonBadConn)
		})
	}
	// A plain http stream on its default port.
	r := mustRead(t, raw, Conn{Scheme: "http", ServerName: "api.example.com", Port: 80})
	if r.Authority() != "api.example.com" {
		t.Fatal(r.Authority())
	}
	// On a non-default port a Host without a port names port 443/80, so
	// it does not match.
	_, err := readOne(t, raw, Conn{Scheme: "https", ServerName: "api.example.com", Port: 8443})
	wantReason(t, err, ReasonHostMismatch)
}

func TestBodyTruncated(t *testing.T) {
	r := mustRead(t, "POST / HTTP/1.1\r\n"+host+"Content-Length: 10\r\n\r\nshort", tlsConn)
	wantReason(t, readAllErr(r.Body), ReasonTruncated)
}

func TestExpectContinue(t *testing.T) {
	r := mustRead(t, "PUT /f HTTP/1.1\r\n"+host+"Expect: 100-Continue\r\nContent-Length: 1\r\n\r\nx", tlsConn)
	if !r.ExpectContinue {
		t.Fatal("ExpectContinue not set")
	}
	if _, ok := r.Header.Get("expect"); ok {
		t.Fatal("Expect passed on")
	}
}
