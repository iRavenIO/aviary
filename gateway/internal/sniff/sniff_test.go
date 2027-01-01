package sniff

import (
	"bytes"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

// The time is checked only with AVIARY_TIMING=1 (tests/README.md).
var checksTime = os.Getenv("AVIARY_TIMING") == "1"

// captureHello returns the first TLS record a real crypto/tls client sends.
func captureHello(t testing.TB, serverName string) []byte {
	t.Helper()
	a, b := net.Pipe()
	defer func() { _ = a.Close(); _ = b.Close() }()
	go func() {
		c := tls.Client(b, &tls.Config{ServerName: serverName, InsecureSkipVerify: true, NextProtos: []string{"h2"}})
		_ = c.Handshake()
	}()
	_ = a.SetReadDeadline(time.Now().Add(5 * time.Second))
	hdr := make([]byte, 5)
	if _, err := io.ReadFull(a, hdr); err != nil {
		t.Fatal(err)
	}
	body := make([]byte, int(hdr[3])<<8|int(hdr[4]))
	if _, err := io.ReadFull(a, body); err != nil {
		t.Fatal(err)
	}
	return append(hdr, body...)
}

type ext struct {
	typ  int
	data []byte
}

func u16(v int) []byte { return []byte{byte(v >> 8), byte(v)} }

func sniExt(names ...string) ext {
	var list []byte
	for _, n := range names {
		list = append(list, 0)
		list = append(list, u16(len(n))...)
		list = append(list, n...)
	}
	return ext{0, append(u16(len(list)), list...)}
}

// helloBody builds a ClientHello handshake body (after the 4-byte handshake header).
func helloBody(exts []ext, withExtBlock bool) []byte {
	var b []byte
	b = append(b, 3, 3)
	b = append(b, make([]byte, 32)...)
	b = append(b, 0)             // session id
	b = append(b, 0, 2, 0x13, 1) // one suite
	b = append(b, 1, 0)          // compression null
	if withExtBlock {
		var e []byte
		for _, x := range exts {
			e = append(e, u16(x.typ)...)
			e = append(e, u16(len(x.data))...)
			e = append(e, x.data...)
		}
		b = append(b, u16(len(e))...)
		b = append(b, e...)
	}
	return b
}

func record(body []byte) []byte {
	hs := append([]byte{1, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}, body...)
	return append([]byte{0x16, 3, 1, byte(len(hs) >> 8), byte(len(hs))}, hs...)
}

func hello(exts ...ext) []byte { return record(helloBody(exts, true)) }

func TestClassifyRealClientHello(t *testing.T) {
	rec := captureHello(t, "Api.Example.com")
	kind, name, need, err := Classify(rec)
	if err != nil || need != 0 || kind != KindTLS || name != "api.example.com" {
		t.Fatalf("got %v %q %d %v", kind, name, need, err)
	}
	// Every strict prefix asks for more and never errors.
	for i := 0; i < len(rec); i++ {
		k, _, need, err := Classify(rec[:i])
		if err != nil || need <= i || need > MaxPrefix || (i > 0 && k != KindTLS) {
			t.Fatalf("prefix %d: kind %v need %d err %v", i, k, need, err)
		}
	}
}

func TestClassifyHTTP(t *testing.T) {
	for _, m := range []string{"GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "PATCH", "TRACE", "CONNECT"} {
		if k, _, need, err := Classify([]byte(m + " / HTTP/1.1\r\n")); k != KindHTTP || need != 0 || err != nil {
			t.Errorf("%s: %v %d %v", m, k, need, err)
		}
	}
	other := []string{
		"PRI * HTTP/2.0\r\n", "get / HTTP/1.1", "GETX / ", "FOO / ", "SSH-2.0-OpenSSH", "GET\t/ ",
		"OPTIONSX ", "\x00\x01", "\x05\x01\x00", "{\"a\":1}",
	}
	for _, s := range other {
		if k, _, need, err := Classify([]byte(s)); k != KindOther || need != 0 || err != nil {
			t.Errorf("%q: %v %d %v", s, k, need, err)
		}
	}
	if _, _, need, _ := Classify([]byte("GE")); need != 3 {
		t.Errorf("GE need %d", need)
	}
}

func TestClassifyTLSRejects(t *testing.T) {
	good := hello(sniExt("a.example.com"))
	if _, name, _, err := Classify(good); err != nil || name != "a.example.com" {
		t.Fatalf("synthetic hello: %q %v", name, err)
	}

	// Split: handshake length claims more than the record holds; the rest would come in a second record.
	split := append([]byte{}, good...)
	split[3], split[4] = 0, byte(len(good)-5-10)
	split = split[:len(good)-10]
	// Two handshake messages in one record.
	trailing := append([]byte{}, good...)
	trailing = append(trailing, 0, 0, 0, 0)
	n := len(trailing) - 5
	trailing[3], trailing[4] = byte(n>>8), byte(n)
	// Too large.
	big := []byte{0x16, 3, 3, 0x40, 0x01}
	// Wrong record version.
	ver := append([]byte{}, good...)
	ver[1] = 2
	ver13 := append([]byte{}, good...)
	ver13[2] = 4
	// Not a ClientHello.
	sh := append([]byte{}, good...)
	sh[5] = 2
	// Session id over 32.
	sid := append([]byte{}, good...)
	sid[5+4+2+32] = 33
	// Odd cipher suite length.
	odd := record(func() []byte { b := helloBody([]ext{sniExt("a.com")}, true); b[2+32+1+1] = 3; return b }())
	// Bad legacy version major.
	lv := record(func() []byte { b := helloBody([]ext{sniExt("a.com")}, true); b[0] = 2; return b }())
	// Extension block length wrong.
	extBad := record(func() []byte {
		b := helloBody([]ext{sniExt("a.com")}, true)
		i := 2 + 32 + 1 + 4 + 2
		b[i+1]++
		return b
	}())
	// Extension data longer than the block.
	extOver := record(append(helloBody(nil, false), 0, 4, 0, 0, 0, 9))

	cases := []struct {
		name string
		in   []byte
		want error
	}{
		{"split record", split, ErrSplitRecord},
		{"trailing data", trailing, ErrTrailingData},
		{"oversized record", big, ErrRecordTooLarge},
		{"empty record", []byte{0x16, 3, 1, 0, 0}, ErrRecordEmpty},
		{"record version 2", ver, ErrRecordVersion},
		{"record version 3.4", ver13, ErrRecordVersion},
		{"not client hello", sh, ErrNotClientHello},
		{"handshake header cut", []byte{0x16, 3, 1, 0, 2, 1, 0}, ErrSplitRecord},
		{"session id over 32", sid, ErrMalformed},
		{"odd suites", odd, ErrMalformed},
		{"legacy version", lv, ErrMalformed},
		{"extension block length", extBad, ErrMalformed},
		{"extension overruns", extOver, ErrMalformed},
		{"truncated body", record([]byte{3, 3, 1, 2}), ErrMalformed},
		{"no extensions", record(helloBody(nil, false)), ErrNoSNI},
		{"no SNI", hello(ext{0x10, []byte{0, 3, 2, 'h', '2'}}), ErrNoSNI},
		{"duplicate extension", hello(sniExt("a.com"), sniExt("a.com")), ErrDuplicateExt},
		{"ECH", hello(sniExt("public.example.com"), ext{0xfe0d, []byte{0}}), ErrEncryptedHello},
		{"ECH before SNI", hello(ext{0xfe0d, []byte{0}}, sniExt("a.com")), ErrEncryptedHello},
		{"ECH draft", hello(sniExt("a.com"), ext{0xfe0a, nil}), ErrEncryptedHello},
		{"ESNI", hello(sniExt("a.com"), ext{0xffce, nil}), ErrEncryptedHello},
		{"two names", hello(sniExt("a.com", "b.com")), ErrUnsupportedName},
		{"empty name list", hello(ext{0, []byte{0, 0}}), ErrUnsupportedName},
		{"empty SNI ext", hello(ext{0, nil}), ErrUnsupportedName},
		{"name type 1", hello(ext{0, []byte{0, 4, 1, 0, 1, 'a'}}), ErrUnsupportedName},
		{"name overruns", hello(ext{0, []byte{0, 4, 0, 0, 9, 'a'}}), ErrUnsupportedName},
		{"list length wrong", hello(ext{0, []byte{0, 9, 0, 0, 1, 'a'}}), ErrUnsupportedName},
		{"empty name", hello(sniExt("")), ErrBadSNI},
		{"IP SNI", hello(sniExt("10.0.0.1")), ErrBadSNI},
		{"wildcard SNI", hello(sniExt("*.a.com")), ErrBadSNI},
		{"trailing dot", hello(sniExt("a.com.")), ErrBadSNI},
		{"NUL in SNI", hello(sniExt("a.com\x00.evil.com")), ErrBadSNI},
		{"CRLF in SNI", hello(sniExt("a.com\r\nX: y")), ErrBadSNI},
		{"non-ASCII SNI", hello(sniExt("bücher.de")), ErrBadSNI},
		{"underscore SNI", hello(sniExt("a_b.com")), ErrBadSNI},
		{"long SNI", hello(sniExt(strings.Repeat("a.", 127) + "com")), ErrBadSNI},
		{"long label", hello(sniExt(strings.Repeat("a", 64) + ".com")), ErrBadSNI},
		{"port in SNI", hello(sniExt("a.com:443")), ErrBadSNI},
		{"localhost SNI", hello(sniExt("localhost")), ErrBadSNI},
		{"under localhost SNI", hello(sniExt("x.LOCALHOST")), ErrBadSNI},
		{"hex last label SNI", hello(sniExt("a.0x1f")), ErrBadSNI},
		{"numeric last label SNI", hello(sniExt("a.123")), ErrBadSNI},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			k, name, need, err := Classify(tc.in)
			if !errors.Is(err, tc.want) || need != 0 || k != KindTLS || name != "" {
				t.Fatalf("got kind %v name %q need %d err %v; want %v", k, name, need, err, tc.want)
			}
		})
	}
}

// chunkConn feeds data in fixed chunks and records every read size.
type chunkConn struct {
	data      []byte
	chunk     int
	maxAsked  int
	total     int
	deadlines []time.Time
}

func (c *chunkConn) Read(p []byte) (int, error) {
	if len(p) > c.maxAsked {
		c.maxAsked = len(p)
	}
	if len(c.data) == 0 {
		return 0, io.EOF
	}
	n := min(len(p), c.chunk, len(c.data))
	copy(p, c.data[:n])
	c.data = c.data[n:]
	c.total += n
	return n, nil
}

func (c *chunkConn) SetReadDeadline(t time.Time) error {
	c.deadlines = append(c.deadlines, t)
	return nil
}

func TestSniffReadsOnlyWhatItNeeds(t *testing.T) {
	rec := captureHello(t, "api.example.com")
	tail := []byte("APPLICATION DATA AFTER HELLO")
	c := &chunkConn{data: append(append([]byte{}, rec...), tail...), chunk: 7}
	res, err := Sniff(c, time.Second)
	if err != nil || res.Kind != KindTLS || res.ServerName != "api.example.com" {
		t.Fatalf("%v %q %v", res.Kind, res.ServerName, err)
	}
	if !bytes.Equal(res.Prefix, rec) || c.total != len(rec) {
		t.Fatalf("read %d bytes, record is %d", c.total, len(rec))
	}
	if len(c.deadlines) != 2 || !c.deadlines[1].IsZero() {
		t.Errorf("deadline not cleared: %v", c.deadlines)
	}

	c = &chunkConn{data: []byte("GET / HTTP/1.1\r\nHost: a\r\n\r\n"), chunk: 1}
	res, err = Sniff(c, time.Second)
	if err != nil || res.Kind != KindHTTP || string(res.Prefix) != "GET " {
		t.Fatalf("http: %v %q %v", res.Kind, res.Prefix, err)
	}
}

func TestSniffNeverReadsPastLimit(t *testing.T) {
	// A record header that claims the maximum, followed by far more data.
	data := append([]byte{0x16, 3, 1, 0x40, 0x00}, bytes.Repeat([]byte{1}, 3*MaxPrefix)...)
	c := &chunkConn{data: data, chunk: 1 << 20}
	res, err := Sniff(c, time.Second)
	if err == nil {
		t.Fatal("junk record accepted")
	}
	if c.total > MaxPrefix || len(res.Prefix) > MaxPrefix || c.maxAsked > MaxPrefix {
		t.Fatalf("read %d, asked %d, limit %d", c.total, c.maxAsked, MaxPrefix)
	}
	c = &chunkConn{data: []byte{0x16, 3, 1, 0xff, 0xff, 1, 2, 3}, chunk: 100}
	if _, err := Sniff(c, time.Second); !errors.Is(err, ErrRecordTooLarge) || c.total != 5 {
		t.Fatalf("oversized header: %v, read %d", err, c.total)
	}
}

func TestSniffShortStream(t *testing.T) {
	c := &chunkConn{data: []byte{0x16, 3, 1}, chunk: 10}
	res, err := Sniff(c, time.Second)
	if !errors.Is(err, ErrShortStream) || res.Kind != KindTLS {
		t.Fatalf("%v %v", res.Kind, err)
	}
	c = &chunkConn{chunk: 10}
	if _, err := Sniff(c, time.Second); !errors.Is(err, ErrShortStream) {
		t.Fatalf("empty: %v", err)
	}
}

func TestSniffTimeout(t *testing.T) {
	// A client that waits for the server to speak first.
	a, b := net.Pipe()
	defer func() { _ = a.Close(); _ = b.Close() }()
	start := time.Now()
	res, err := Sniff(a, 100*time.Millisecond)
	if !errors.Is(err, ErrTimeout) || res.Kind != KindOther {
		t.Fatalf("%v %v", res.Kind, err)
	}
	if checksTime && time.Since(start) > 2*time.Second {
		t.Fatal("timeout not kept")
	}
	// A slow client that sends a partial hello and stops.
	go func() { _, _ = b.Write([]byte{0x16, 3, 1, 0, 50, 1}) }()
	res, err = Sniff(a, 100*time.Millisecond)
	if !errors.Is(err, ErrTimeout) || res.Kind != KindTLS || len(res.Prefix) != 6 {
		t.Fatalf("partial: %v %d %v", res.Kind, len(res.Prefix), err)
	}
	// The deadline was cleared: a later read is not cut short.
	go func() { _, _ = b.Write([]byte("x")) }()
	_ = a.SetReadDeadline(time.Time{})
	buf := make([]byte, 1)
	if _, err := a.Read(buf); err != nil {
		t.Fatalf("read after sniff: %v", err)
	}
}

// emptyConn returns no bytes and no error forever.
type emptyConn struct{}

func (emptyConn) Read([]byte) (int, error)        { return 0, nil }
func (emptyConn) SetReadDeadline(time.Time) error { return nil }

func TestSniffSpinningReader(t *testing.T) {
	if _, err := Sniff(emptyConn{}, 50*time.Millisecond); !errors.Is(err, ErrTimeout) {
		t.Fatalf("%v", err)
	}
}

func TestKindString(t *testing.T) {
	if KindTLS.String() != "tls" || KindHTTP.String() != "http" || KindOther.String() != "other" {
		t.Fatal("kind names")
	}
}
