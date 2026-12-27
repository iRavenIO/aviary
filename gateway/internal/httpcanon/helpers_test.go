package httpcanon

import (
	"bufio"
	"errors"
	"io"
	"strings"
	"testing"
)

// secretMarker stands in for a credential. It must never appear in an
// error text.
const secretMarker = "avx_ph_MARKER_9f3c2b"

var tlsConn = Conn{Scheme: "https", ServerName: "api.example.com", Port: 443}

func reader(s string) *bufio.Reader { return bufio.NewReader(strings.NewReader(s)) }

func readOne(t *testing.T, raw string, c Conn) (*Request, error) {
	t.Helper()
	return ReadRequest(reader(raw), c)
}

func mustRead(t *testing.T, raw string, c Conn) *Request {
	t.Helper()
	r, err := readOne(t, raw, c)
	if err != nil {
		t.Fatalf("ReadRequest: %v", err)
	}
	return r
}

func wantReason(t *testing.T, err error, want Reason) {
	t.Helper()
	if err == nil {
		t.Fatalf("accepted; want refusal %q", want)
	}
	got, ok := ReasonOf(err)
	if !ok {
		t.Fatalf("error %v is not a refusal; want %q", err, want)
	}
	if got != want {
		t.Fatalf("reason %q (%v); want %q", got, err, want)
	}
	if strings.Contains(err.Error(), secretMarker) {
		t.Fatalf("error text holds the secret marker: %v", err)
	}
}

func readAll(t *testing.T, r io.Reader) []byte {
	t.Helper()
	b, err := io.ReadAll(r)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	return b
}

func readAllErr(r io.Reader) error {
	_, err := io.ReadAll(r)
	if errors.Is(err, io.EOF) {
		return nil
	}
	return err
}
