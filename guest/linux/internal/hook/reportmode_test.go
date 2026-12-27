package hook

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// listenMode opens a datagram socket in a short temporary folder (the path
// of a Unix socket is limited to about 100 bytes on macOS).
func listenMode(t *testing.T) (string, *net.UnixConn) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avm")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "m.sock")
	conn, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: path, Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return path, conn
}

// received returns the datagrams the hook sent, read up to a sentinel this
// test sends after the hook ended. Datagrams of one socket arrive in order,
// so no wait or deadline is needed.
func received(t *testing.T, path string, conn *net.UnixConn) []string {
	t.Helper()
	const sentinel = "--end--"
	c, err := net.Dial("unixgram", path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	if _, err := c.Write([]byte(sentinel)); err != nil {
		t.Fatal(err)
	}
	var out []string
	buf := make([]byte, 1024)
	for {
		n, err := conn.Read(buf)
		if err != nil {
			t.Fatal(err)
		}
		if string(buf[:n]) == sentinel {
			return out
		}
		out = append(out, string(buf[:n]))
	}
}

func TestReportModeSendsAKnownMode(t *testing.T) {
	for _, mode := range []string{"default", "acceptEdits", "plan", "bypassPermissions"} {
		path, conn := listenMode(t)
		in := `{"hook_event_name":"PostToolUse","permission_mode":"` + mode + `","tool_name":"Bash"}`
		if code := ReportMode(strings.NewReader(in), path); code != 0 {
			t.Fatalf("code %d", code)
		}
		got := received(t, path, conn)
		if len(got) != 1 || got[0] != mode {
			t.Fatalf("%s: got %q", mode, got)
		}
	}
}

// Negative: an input the hook does not trust sends nothing and exits 0.
func TestReportModeSendsNothingForBadInput(t *testing.T) {
	cases := map[string]string{
		"unknown mode":     `{"permission_mode":"yolo"}`,
		"long value":       `{"permission_mode":"` + strings.Repeat("a", 10000) + `"}`,
		"missing field":    `{"hook_event_name":"PostToolUse"}`,
		"not a string":     `{"permission_mode":3}`,
		"null":             `{"permission_mode":null}`,
		"other case":       `{"PERMISSION_MODE":"plan"}`,
		"invalid JSON":     `{"permission_mode":"plan"`,
		"not an object":    `["plan"]`,
		"empty":            ``,
		"not UTF-8":        "{\"permission_mode\":\"plan\",\"x\":\"\xff\"}",
		"control in value": `{"permission_mode":"plan\n"}`,
	}
	for name, in := range cases {
		path, conn := listenMode(t)
		if code := ReportMode(strings.NewReader(in), path); code != 0 {
			t.Fatalf("%s: code %d", name, code)
		}
		if got := received(t, path, conn); len(got) != 0 {
			t.Fatalf("%s: sent %q", name, got)
		}
	}
}

// Negative: an input over InputBytes is not parsed, even when it starts with
// a known mode.
func TestReportModeSendsNothingForOversizedInput(t *testing.T) {
	path, conn := listenMode(t)
	in := `{"permission_mode":"plan","pad":"` + strings.Repeat("a", InputBytes) + `"}`
	if code := ReportMode(strings.NewReader(in), path); code != 0 {
		t.Fatalf("code %d", code)
	}
	if got := received(t, path, conn); len(got) != 0 {
		t.Fatalf("sent %q", got)
	}
}

// Negative: no socket (an older guest, or a run without the reader) is not
// an error and does not wait.
func TestReportModeWithoutSocketExitsZero(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "none.sock")
	if code := ReportMode(strings.NewReader(`{"permission_mode":"plan"}`), missing); code != 0 {
		t.Fatalf("code %d", code)
	}
}

// Negative: a reader that fails is "send nothing", not a failure.
func TestReportModeReadErrorExitsZero(t *testing.T) {
	path, conn := listenMode(t)
	if code := ReportMode(failingReader{}, path); code != 0 {
		t.Fatalf("code %d", code)
	}
	if got := received(t, path, conn); len(got) != 0 {
		t.Fatalf("sent %q", got)
	}
}
