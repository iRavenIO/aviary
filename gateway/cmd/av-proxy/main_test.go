package main

import (
	"bytes"
	"os"
	"strings"
	"testing"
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
