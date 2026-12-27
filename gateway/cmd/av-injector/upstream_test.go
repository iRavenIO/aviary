//go:build !aviary_standin

package main

import (
	"crypto/x509"
	"errors"
	"io"
	"log/slog"
	"reflect"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
)

// TestServeUsesTheGuardedDial: the configuration serve starts the injector
// with has GuardDial, the system resolver and the system roots. It is taken
// where the server is made, so a change anywhere before that is seen.
func TestServeUsesTheGuardedDial(t *testing.T) {
	fds := [3][2]int{}
	for i := range fds {
		var err error
		if fds[i], err = syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0); err != nil {
			t.Fatal(err)
		}
		// serve closes its own end.
		t.Cleanup(func() { _ = syscall.Close(fds[i][1]) })
	}
	var want inject.Config
	if err := upstream(&want); err != nil {
		t.Fatal(err)
	}
	var got *inject.Config
	stop := errors.New("the test has seen the configuration")
	o := options{runID: "run", fds: descriptors{proxy: fds[0][0], control: fds[1][0], record: fds[2][0]}}
	code, err := serve(o, slog.New(slog.NewTextHandler(io.Discard, nil)), nil,
		func(cfg inject.Config) (*inject.Server, error) { got = &cfg; return nil, stop })
	if code != 1 || !errors.Is(err, stop) || got == nil {
		t.Fatalf("code %d, error %v", code, err)
	}
	if reflect.ValueOf(got.Dial).Pointer() != reflect.ValueOf(inject.GuardDial).Pointer() {
		t.Error("the product does not dial with GuardDial")
	}
	if got.Roots == nil || !got.Roots.Equal(want.Roots) {
		t.Error("the product does not use the system roots")
	}
	if got.LookupNetIP != nil || got.LocalAddrs != nil || got.Now != nil {
		t.Error("the product does not use the system resolver, interfaces and clock")
	}
	if got.RunID != "run" || got.Records == nil || got.Logger == nil {
		t.Error("the run id, records or logger is missing")
	}
}

// TestSystemRootsAreKnown: the pool compared above is the system's own.
func TestSystemRootsAreKnown(t *testing.T) {
	roots, err := x509.SystemCertPool()
	if err != nil {
		t.Fatal(err)
	}
	var cfg inject.Config
	if err := upstream(&cfg); err != nil {
		t.Fatal(err)
	}
	if !cfg.Roots.Equal(roots) || cfg.Roots.Equal(x509.NewCertPool()) {
		t.Fatal("upstream does not give the system roots")
	}
}
