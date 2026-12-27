package run

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

func modeRunner(t *testing.T, gap time.Duration) (*Runner, string, func() []string, chan string) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avr")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "d", "m.sock")
	r := New(Config{ModeSocket: path, ModeRepeatGap: gap, Log: func(string, ...any) {}})
	var mu sync.Mutex
	var got []string
	seen := make(chan string, 256)
	r.OnMode(func(m proto.PermissionMode) {
		mu.Lock()
		got = append(got, m.Mode)
		mu.Unlock()
		seen <- m.Mode
	})
	r.openModeReports(os.Getuid(), os.Getgid())
	t.Cleanup(r.closeModeReports)
	return r, path, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), got...)
	}, seen
}

func sendDatagram(t *testing.T, path string, data []byte) {
	t.Helper()
	conn, err := net.Dial("unixgram", path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	// macOS keeps only 4096 bytes of datagrams per socket and answers a full
	// buffer with ENOBUFS where Linux blocks; wait for the reader and retry,
	// so the test does not depend on how fast the reader runs.
	for {
		_, err := conn.Write(data)
		if err == nil {
			return
		}
		if !errors.Is(err, syscall.ENOBUFS) {
			t.Fatal(err)
		}
		time.Sleep(time.Millisecond)
	}
}

// Negative: a flood of reports, bad values among them, gives one message
// per change of a known value while the repeat gap has not passed (an hour
// here, so the test does not depend on the machine's speed). The datagrams
// are read in order, so the last known value marks the end of the flood.
func TestModeReportsSendOnlyChangesOfKnownValues(t *testing.T) {
	_, path, got, seen := modeRunner(t, time.Hour)
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("socket mode %v, %v", info, err)
	}
	flood := [][]byte{
		[]byte("plan"), []byte("plan"), []byte("yolo"), []byte(""),
		[]byte(strings.Repeat("p", 100)), []byte("plan\x00"), []byte("Plan"),
		[]byte("plan"), []byte("acceptEdits"), []byte("acceptEdits"), []byte("default"),
	}
	for i := 0; i < 50; i++ {
		flood = append(flood, []byte("default"))
	}
	for _, d := range flood {
		sendDatagram(t, path, d)
	}
	for _, want := range []string{"plan", "acceptEdits", "default"} {
		if m := <-seen; m != want {
			t.Fatalf("got %q, want %q (all %q)", m, want, got())
		}
	}
	// A new known value after the flood is the next and only message.
	sendDatagram(t, path, []byte("bypassPermissions"))
	if m := <-seen; m != "bypassPermissions" {
		t.Fatalf("got %q (all %q)", m, got())
	}
	if all := got(); len(all) != 4 {
		t.Fatalf("messages %q", all)
	}
}

// Closing removes the socket and ends the reader; a closed runner opens none.
func TestModeReportsCloseRemovesTheSocket(t *testing.T) {
	r, path, _, _ := modeRunner(t, 0)
	r.closeModeReports()
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("socket left: %v", err)
	}
	r.closeModeReports() // twice is fine
}

// A repeat of the last mode is sent again once the gap passed (it answers a live set that did nothing). A negative gap sends each one;
// bad values are still dropped.
func TestModeReportsSendRepeatsAfterTheGap(t *testing.T) {
	_, path, got, seen := modeRunner(t, -1)
	for _, d := range [][]byte{[]byte("plan"), []byte("yolo"), []byte("plan"), []byte("plan")} {
		sendDatagram(t, path, d)
	}
	for i := 0; i < 3; i++ {
		if m := <-seen; m != "plan" {
			t.Fatalf("got %q (all %q)", m, got())
		}
	}
	sendDatagram(t, path, []byte("default"))
	if m := <-seen; m != "default" {
		t.Fatalf("got %q (all %q)", m, got())
	}
	if all := got(); len(all) != 4 {
		t.Fatalf("messages %q", all)
	}
}

// No socket path means no reports and no error.
func TestModeReportsWithoutPathOpenNothing(t *testing.T) {
	r := New(Config{Log: func(string, ...any) {}})
	r.openModeReports(0, 0)
	if r.modes != nil {
		t.Fatal("opened a socket")
	}
}
