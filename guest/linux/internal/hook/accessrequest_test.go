package hook

import (
	"bufio"
	"bytes"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// fakeListener serves one connection on a new socket: it reads one line,
// passes it to seen and writes answer ("" writes nothing and holds the
// connection open until the test ends).
func fakeListener(t *testing.T, answer string) (string, chan string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avh")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "a.sock")
	ln, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	t.Cleanup(func() { close(done); _ = ln.Close() })
	seen := make(chan string, 1)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		line, _ := bufio.NewReader(conn).ReadString('\n')
		seen <- line
		if answer == "" {
			<-done
			return
		}
		_, _ = conn.Write([]byte(answer))
	}()
	return path, seen
}

func request(args []string, socket string, wait time.Duration) (int, string, string) {
	var out, errOut bytes.Buffer
	code := Request(args, socket, wait, &out, &errOut)
	return code, out.String(), errOut.String()
}

func TestRequestAllowedRoundTrip(t *testing.T) {
	path, seen := fakeListener(t, "allowed\n")
	code, out, _ := request([]string{"host", "example.com", "--port", "8443", "--reason", "docs\nplease"}, path, 5*time.Second)
	if code != AccessAllowed || out != "allowed\n" {
		t.Fatalf("code %d, out %q", code, out)
	}
	line := <-seen
	want := `{"kind":"host","target":"example.com","port":8443,"reason":"docs please"}` + "\n"
	if line != want {
		t.Fatalf("sent %q", line)
	}
	if _, err := proto.DecodeAccessLine([]byte(strings.TrimSuffix(line, "\n"))); err != nil {
		t.Fatal(err)
	}
}

func TestRequestDenied(t *testing.T) {
	path, _ := fakeListener(t, "denied\n")
	if code, out, _ := request([]string{"host", "example.com", "--reason=x"}, path, 5*time.Second); code != AccessDenied || out != "denied\n" {
		t.Fatalf("code %d, out %q", code, out)
	}
	// An answer the client does not know is denied too.
	path, _ = fakeListener(t, "yes\n")
	if code, out, _ := request([]string{"host", "example.com"}, path, 5*time.Second); code != AccessDenied || out != "denied\n" {
		t.Fatalf("code %d, out %q", code, out)
	}
}

// Negative: no answer in the wait prints "denied" and exits 4. The wait is
// shortened here; the real one is AccessWait, 130 seconds.
func TestRequestNoAnswerInTimeIsDenied(t *testing.T) {
	if AccessWait != 130*time.Second {
		t.Fatalf("AccessWait is %s", AccessWait)
	}
	path, _ := fakeListener(t, "")
	code, out, _ := request([]string{"host", "example.com"}, path, 50*time.Millisecond)
	if code != AccessNoAnswer || out != "denied\n" {
		t.Fatalf("code %d, out %q", code, out)
	}
}

// Negative: a missing socket, and a listener that closes with no answer,
// print "denied" and exit 4.
func TestRequestWithoutSocketIsDenied(t *testing.T) {
	code, out, _ := request([]string{"host", "example.com"}, "/tmp/avh-none/none.sock", time.Second)
	if code != AccessNoAnswer || out != "denied\n" {
		t.Fatalf("code %d, out %q", code, out)
	}
	path, _ := fakeListener(t, "allowed")
	if code, out, _ := request([]string{"host", "example.com"}, path, 5*time.Second); code != AccessNoAnswer || out != "denied\n" {
		t.Fatalf("an answer without a line feed: code %d, out %q", code, out)
	}
}

// Negative: bad arguments exit 2 and send nothing.
func TestRequestBadArgumentsSendNothing(t *testing.T) {
	for _, args := range [][]string{
		nil,
		{"host"},
		{"anything", "example.com"},
		{"host", ""},
		{"host", "exa\x00mple.com"},
		{"host", "example.com\nevil.com"},
		{"host", strings.Repeat("a", proto.AccessTargetBytes+1)},
		{"host", "example.com", "--port"},
		{"host", "example.com", "--port", "0"},
		{"host", "example.com", "--port", "65536"},
		{"host", "example.com", "--port", "x"},
		{"host", "example.com", "--allow"},
	} {
		code, out, errOut := request(args, "/tmp/avh-none/none.sock", time.Second)
		if code != AccessUsage || out != "" || !strings.Contains(errOut, "usage:") {
			t.Errorf("%q: code %d, out %q", args, code, out)
		}
	}
}

// A long reason is cut to the bound, so the line stays within the input
// bound of the listener.
func TestRequestLongReasonIsCut(t *testing.T) {
	line, err := accessLine([]string{"host", "example.com", "--reason", strings.Repeat("\"", 4000)})
	if err != nil {
		t.Fatal(err)
	}
	if len(line) > proto.AccessInputBytes+1 {
		t.Fatalf("line of %d bytes", len(line))
	}
}
