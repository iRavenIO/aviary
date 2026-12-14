package main

import (
	"bufio"
	"io"
	"net/http"
	"os"
	"strings"
	"syscall"
	"testing"
)

// Negative: the cache refuses any address that is not a loopback IP.
func TestRefusesNonLoopback(t *testing.T) {
	for _, addr := range []string{"0.0.0.0:5000", ":5000", "[::]:5000", "192.168.1.2:5000", "localhost:5000", "example.com:5000"} {
		if code := run([]string{"-root", t.TempDir(), "-listen", addr}, io.Discard, io.Discard, nil); code != 2 {
			t.Errorf("%s: exit %d, want 2", addr, code)
		}
	}
}

func TestFlags(t *testing.T) {
	if code := run(nil, io.Discard, io.Discard, nil); code != 2 {
		t.Fatalf("no -root: exit %d", code)
	}
	if code := run([]string{"-root", t.TempDir(), "extra"}, io.Discard, io.Discard, nil); code != 2 {
		t.Fatalf("positional: exit %d", code)
	}
	// Negative (task K2): one blob is capped at 8 GiB; the flag may not raise it.
	if code := run([]string{"-root", t.TempDir(), "-max-blob-bytes", "8589934593"}, io.Discard, io.Discard, nil); code != 2 {
		t.Fatalf("blob limit over the cap: exit %d", code)
	}
}

func TestServesAndStops(t *testing.T) {
	pr, pw := io.Pipe()
	sig := make(chan os.Signal, 1)
	done := make(chan int, 1)
	go func() { done <- run([]string{"-root", t.TempDir()}, pw, io.Discard, sig) }()
	line, err := bufio.NewReader(pr).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	addr := strings.TrimSpace(strings.TrimPrefix(line, "listening "))
	if !strings.HasPrefix(addr, "127.0.0.1:") {
		t.Fatalf("bound %q", addr)
	}
	resp, err := http.Get("http://" + addr + "/v2/")
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != 200 || resp.Header.Get("Docker-Distribution-API-Version") == "" {
		t.Fatalf("/v2/: %d", resp.StatusCode)
	}
	sig <- syscall.SIGTERM
	if code := <-done; code != 0 {
		t.Fatalf("exit %d", code)
	}
}
