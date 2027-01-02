//go:build linux

package run

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The kernel names the sender of every datagram (SO_PASSCRED); a datagram longer than the
// buffer is cut and carries no sender.
func TestSiftReadRealNamesTheSender(t *testing.T) {
	path := filepath.Join(t.TempDir(), "d", "s.sock")
	conn, err := listenModeSocket(path, os.Getuid(), os.Getgid(), 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	if err := siftCredentials(conn); err != nil {
		t.Fatal(err)
	}
	send, err := net.Dial("unixgram", path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = send.Close() }()
	buf := make([]byte, 16)
	if _, err := send.Write([]byte("short")); err != nil {
		t.Fatal(err)
	}
	n, uid, err := siftReadReal(conn, buf)
	if err != nil || n != 5 || uid != os.Getuid() {
		t.Fatalf("read %d, uid %d, %v", n, uid, err)
	}
	if _, err := send.Write([]byte(strings.Repeat("x", 64))); err != nil {
		t.Fatal(err)
	}
	if _, uid, err := siftReadReal(conn, buf); err != nil || uid != -1 {
		t.Fatalf("a cut datagram has uid %d, %v", uid, err)
	}
}
