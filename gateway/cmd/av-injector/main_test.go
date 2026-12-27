package main

import (
	"bytes"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestVersion(t *testing.T) {
	var out, errOut bytes.Buffer
	if code := run([]string{"--version"}, &out, &errOut, nil); code != 0 {
		t.Fatalf("exit code %d: %s", code, errOut.String())
	}
	if got, want := out.String(), "av-injector 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

// TestBadFlags: every flag error exits with 2 before any descriptor is
// touched. No flag takes a secret.
func TestBadFlags(t *testing.T) {
	cases := map[string][]string{
		"no descriptors":  {"--run-id", "r"},
		"low descriptor":  {"--proxy-fd", "2", "--control-fd", "4", "--record-fd", "5", "--run-id", "r"},
		"same descriptor": {"--proxy-fd", "3", "--control-fd", "3", "--record-fd", "5", "--run-id", "r"},
		"no run id":       {"--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5"},
		"extra argument":  {"--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id", "r", "x"},
		"given on a Mac":  {"--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id", "r", "--given", "/x"},
		"secret flag":     {"--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id", "r", "--secret", "s"},
	}
	for name, args := range cases {
		t.Run(name, func(t *testing.T) {
			var out, errOut bytes.Buffer
			if code := run(args, &out, &errOut, nil); code != 2 {
				t.Fatalf("exit code %d, want 2", code)
			}
		})
	}
}

// TestControlMustBeChannel: a regular file as the control descriptor is
// refused, so secrets never come from a file.
func TestReadLogin(t *testing.T) {
	path := filepath.Join(t.TempDir(), cloneFile)
	if b, err := readLogin(path); b != nil || err != nil {
		t.Errorf("no file: %q %v", b, err)
	}
	for _, c := range []struct {
		size int
		ok   bool
	}{{wire.MaxCredentialBytes, true}, {wire.MaxCredentialBytes + 1, false}} {
		if err := os.WriteFile(path, make([]byte, c.size), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := readLogin(path); (err == nil) != c.ok {
			t.Errorf("%d bytes: %v", c.size, err)
		}
	}
}

func TestControlMustBeChannel(t *testing.T) {
	f, err := os.CreateTemp(t.TempDir(), "control")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	fd := int(f.Fd())
	args := []string{
		"--control-fd", strconv.Itoa(fd),
		"--proxy-fd", strconv.Itoa(fd + 100), "--record-fd", strconv.Itoa(fd + 101), "--run-id", "r",
	}
	var out, errOut bytes.Buffer
	if code := run(args, &out, &errOut, nil); code != 1 {
		t.Fatalf("exit code %d, want 1", code)
	}
	if !strings.Contains(errOut.String(), "not a pipe or a stream socket") {
		t.Fatalf("log: %s", errOut.String())
	}
}
