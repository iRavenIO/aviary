package main

import (
	"bytes"
	"testing"
)

func TestRun(t *testing.T) {
	var buf bytes.Buffer
	if code := run(&buf); code != 0 {
		t.Fatalf("exit code %d", code)
	}
	if got, want := buf.String(), "aviary-guest 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}
