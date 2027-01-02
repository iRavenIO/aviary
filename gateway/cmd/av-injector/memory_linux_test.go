package main

import (
	"testing"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/gateway/internal/nodump"
)

func TestNotDumpable(t *testing.T) {
	if err := nodump.Set(); err != nil {
		t.Fatal(err)
	}
	if n, err := unix.PrctlRetInt(unix.PR_GET_DUMPABLE, 0, 0, 0, 0); err != nil || n != 0 {
		t.Fatalf("dumpable %d %v", n, err)
	}
}
