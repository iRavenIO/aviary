package main

import (
	"bytes"
	"crypto/x509"
	"encoding/pem"
	"io"
	"os"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

func TestVersion(t *testing.T) {
	var out, errb bytes.Buffer
	if code := run([]string{"--version"}, &out, &errb, nil); code != 0 {
		t.Fatalf("exit %d: %s", code, errb.String())
	}
	if got := out.String(); got != "av-proxy 0.0.0\n" {
		t.Fatalf("got %q", got)
	}
}

func TestBadFlags(t *testing.T) {
	ok := []string{"--netstack-fd", "3", "--injector-fd", "4", "--control-fd", "5", "--record-fd", "6",
		"--rules", "/nonexistent", "--run-id", "r1"}
	cases := map[string][]string{
		"no descriptors":  {"--rules", "x", "--run-id", "r1"},
		"stdin":           replace(ok, "3", "0"),
		"same descriptor": replace(ok, "4", "3"),
		"no rules":        ok[:8],
		"no run id":       append([]string(nil), ok[:10]...),
		"extra argument":  append(append([]string(nil), ok...), "x"),
		"unknown flag":    append(append([]string(nil), ok...), "--listen", ":80"),
	}
	for name, args := range cases {
		var out, errb bytes.Buffer
		if code := run(args, &out, &errb, nil); code != 2 {
			t.Errorf("%s: exit %d", name, code)
		}
	}
}

func replace(args []string, from, to string) []string {
	out := append([]string(nil), args...)
	for i, a := range out {
		if a == from {
			out[i] = to
			return out
		}
	}
	return out
}

// A descriptor that is a regular file is refused before anything is read.
func TestRegularFileRefused(t *testing.T) {
	dir := t.TempDir()
	f, err := os.CreateTemp(dir, "fd")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	fd := int(f.Fd())
	if fd < 3 {
		t.Skip("descriptor below 3")
	}
	_, err = channel(fd, "control")
	if err == nil || !strings.Contains(err.Error(), "not a pipe") {
		t.Fatalf("got %v", err)
	}
	if _, err := unixConn(fd, "netstack"); err == nil {
		t.Fatal("regular file taken as a socket")
	}
}

// A missing rules folder fails the run with exit 1 and no descriptor read.
func TestMissingRules(t *testing.T) {
	var out, errb bytes.Buffer
	args := []string{"--netstack-fd", "100", "--injector-fd", "101", "--control-fd", "102", "--record-fd", "103",
		"--rules", t.TempDir() + "/missing", "--run-id", "r1"}
	if code := run(args, &out, &errb, nil); code != 1 {
		t.Fatalf("exit %d", code)
	}
	if !strings.Contains(errb.String(), `"level":"ERROR"`) {
		t.Fatalf("log %q", errb.String())
	}
}

// G21: the command makes the run CA and its first record is the CA
// certificate, before it reads the start frame; no private key form shows
// on standard error or in the records.
func TestFirstRecordIsCACertificate(t *testing.T) {
	cr, cw, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	rr, rw, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	ns, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	inj, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		for _, fd := range []int{ns[1], inj[1]} {
			_ = syscall.Close(fd)
		}
		_ = cw.Close()
		_ = rr.Close()
	}()
	const runID = "run-main-1"
	args := []string{
		"--netstack-fd", strconv.Itoa(ns[0]), "--injector-fd", strconv.Itoa(inj[0]),
		"--control-fd", strconv.Itoa(int(cr.Fd())), "--record-fd", strconv.Itoa(int(rw.Fd())),
		"--rules", "../../../apps/Aviary/Resources/rules", "--run-id", runID,
	}
	var out, errb syncWriter
	done := make(chan int, 1)
	go func() { done <- run(args, &out, &errb, nil) }()

	// The first record arrives with nothing written on the control pipe.
	_ = rr.SetReadDeadline(time.Now().Add(10 * time.Second))
	r := wire.NewReader(rr)
	m, err := wire.ReadMessage(r, wire.RecordChannel)
	if err != nil {
		t.Fatalf("first record: %v", err)
	}
	cc, ok := m.(wire.CACertificate)
	if !ok {
		t.Fatalf("first record %s", m.Type())
	}
	block, _ := pem.Decode([]byte(cc.Certificate))
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil || !cert.IsCA || cert.Subject.CommonName != "Aviary Run "+runID {
		t.Fatalf("certificate %v %v", err, cert)
	}

	w := wire.NewWriter(cw)
	for _, msg := range []wire.Message{wire.Start{Mode: wire.ModeAllowlist}, wire.Stop{}} {
		if err := wire.WriteMessage(w, msg); err != nil {
			t.Fatal(err)
		}
	}
	select {
	case code := <-done:
		if code != 0 {
			t.Fatalf("exit %d: %s", code, errb.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatal("av-proxy did not stop")
	}
	rest, _ := io.ReadAll(rr)
	for name, b := range map[string]string{"stderr": errb.String(), "records": string(rest)} {
		// The fixed start of a P-256 PKCS#8 key in base64, and the PEM label.
		for _, bad := range []string{"PRIVATE KEY", "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEH"} {
			if strings.Contains(b, bad) {
				t.Fatalf("%s holds a key form", name)
			}
		}
	}
}

type syncWriter struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (w *syncWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.b.Write(p)
}

func (w *syncWriter) String() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.b.String()
}
