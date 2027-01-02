package main

import (
	"fmt"
	"net"
	"os"
	"syscall"
)

// This file stands beside main.go of av-line in the tests: descriptors in the place of the named sockets and the closed room of a
// keeper pod, which a Mac does not have. What serves the line is the program's own.
func init() {
	if os.Getenv("AVIARY_TEST_LINE") == "" {
		return
	}
	var conns [3]*net.UnixConn
	for i := range conns {
		f := os.NewFile(uintptr(3+i), "keeper")
		c, err := net.FileConn(f)
		if err != nil {
			_, _ = fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		_ = f.Close()
		conns[i] = c.(*net.UnixConn)
	}
	// The injector of these tests makes no call over the line.
	two, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		_, _ = fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	calls, err := net.FileConn(os.NewFile(uintptr(two[0]), "injector"))
	if err != nil {
		_, _ = fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := serve(conns[1], conns[2], conns[0], calls.(*net.UnixConn)); err != nil {
		_, _ = fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(0)
}
