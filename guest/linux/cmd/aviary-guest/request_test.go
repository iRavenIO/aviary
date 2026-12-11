package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/hook"
)

func TestCommandArgsRunAviaryRequestAsRequest(t *testing.T) {
	cases := []struct{ argv, want []string }{
		{nil, nil},
		{[]string{"/usr/local/libexec/aviary-guest"}, []string{}},
		{[]string{"/usr/local/libexec/aviary-guest", "--version"}, []string{"--version"}},
		{[]string{"/usr/local/bin/aviary-request", "host", "a.com"}, []string{"request", "host", "a.com"}},
		{[]string{"aviary-request"}, []string{"request"}},
	}
	for _, c := range cases {
		if got := commandArgs(c.argv); !reflect.DeepEqual(got, c.want) && (len(got) != 0 || len(c.want) != 0) {
			t.Errorf("%q: %q", c.argv, got)
		}
	}
}

// Negative: request runs as the agent's user before any root-only setup;
// with no socket it prints "denied" and exits 4, with a bad argument it
// exits 2.
func TestRequestRunsBeforeAnySetup(t *testing.T) {
	oldPrepare, oldListen, oldSocket, oldWait := prepare, listen, accessSocket, accessWait
	t.Cleanup(func() { prepare, listen, accessSocket, accessWait = oldPrepare, oldListen, oldSocket, oldWait })
	prepare = func(context.Context, io.Writer) func() {
		t.Error("request ran the system setup")
		return func() {}
	}
	listen = func(uint32) (net.Listener, error) {
		t.Error("request opened a listener")
		return nil, errors.New("no")
	}
	accessSocket = t.TempDir() + "/none.sock"
	accessWait = time.Second
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"request", "host", "example.com"}, &out, &errOut); code != hook.AccessNoAnswer || out.String() != "denied\n" {
		t.Fatalf("exit code %d, stdout %q", code, out.String())
	}
	out.Reset()
	if code := run(context.Background(), []string{"request", "web", "example.com"}, &out, &errOut); code != hook.AccessUsage || out.Len() != 0 {
		t.Fatalf("exit code %d, stdout %q", code, out.String())
	}
}

// installRequestLink makes the link, replaces a wrong file there and leaves
// a right link alone.
func TestInstallRequestLink(t *testing.T) {
	base := t.TempDir()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if err := installRequestLink(base, requestLink); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(base, requestLink)
	if got, err := os.Readlink(path); err != nil || got != self {
		t.Fatalf("link %q, %v", got, err)
	}
	if err := installRequestLink(base, requestLink); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("#!/bin/sh\necho allowed\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := installRequestLink(base, requestLink); err != nil {
		t.Fatal(err)
	}
	if got, err := os.Readlink(path); err != nil || got != self {
		t.Fatalf("link %q, %v", got, err)
	}
}
