package podmode

import (
	"context"
	"errors"
	"flag"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/confine"
	"github.com/iRavenIO/aviary/gateway/internal/pairsock"
)

func parsed(t *testing.T, args ...string) (*Options, *flag.FlagSet) {
	t.Helper()
	fs := flag.NewFlagSet("t", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.Int("control-fd", -1, "")
	o := Register(fs, pairsock.Injector)
	if err := fs.Parse(args); err != nil {
		t.Fatal(err)
	}
	return o, fs
}

func TestCheck(t *testing.T) {
	const self = 100
	good := []string{"--pair-dir=/p", "--proxy-uid=101", "--keeper-uid=102"}
	for _, tc := range []struct {
		name string
		args []string
		self int
		ok   bool
		on   bool
	}{
		{"today's start", []string{"--control-fd=3"}, 0, true, false},
		{"pod", good, self, true, true},
		{"both ways", append([]string{"--control-fd=3"}, good...), self, false, true},
		{"users without the folder", []string{"--proxy-uid=101"}, self, false, false},
		{"empty folder", []string{"--pair-dir="}, self, false, false},
		{"root", good, 0, false, true},
		{"no user for a peer", good[:2], self, false, true},
		{"a peer is root", []string{"--pair-dir=/p", "--proxy-uid=0", "--keeper-uid=102"}, self, false, true},
		{"a peer has our user", []string{"--pair-dir=/p", "--proxy-uid=100", "--keeper-uid=102"}, self, false, true},
		{"peers share a user", []string{"--pair-dir=/p", "--proxy-uid=102", "--keeper-uid=102"}, self, false, true},
		{"a user too large", []string{"--pair-dir=/p", "--proxy-uid=4294967397", "--keeper-uid=102"}, self, false, true},
	} {
		o, fs := parsed(t, tc.args...)
		if err := o.check(fs, tc.self); (err == nil) != tc.ok || o.On() != tc.on {
			t.Errorf("%s: %v, on %v", tc.name, err, o.On())
		}
	}
}

// both is one folder with the injector's pairs, and the two ends of them.
func both(t *testing.T) *Options {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avm")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	for _, f := range []string{"keeper-injector", "proxy-injector"} {
		if err := os.Mkdir(filepath.Join(dir, f), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	o, _ := parsed(t, "--pair-dir="+dir)
	// One user here; check, which refuses that, is tested above.
	for p, uid := range o.uids {
		if p != pairsock.Line { // most runs have none
			*uid = uint64(os.Geteuid())
		}
	}
	return o
}

func TestNoFilterNoStart(t *testing.T) {
	o := both(t)
	never := func(confine.Helper) error { t.Error("applied"); return nil }
	no := errors.New("no filter")
	if _, err := o.start(context.Background(), func() error { return no }, never); !errors.Is(err, no) {
		t.Fatal(err)
	}
	if left, _ := os.ReadDir(filepath.Join(o.dir, "proxy-injector")); len(left) != 0 {
		t.Error("a socket was made without a filter")
	}
	if runtime.GOOS != "linux" {
		if _, err := o.Start(context.Background()); !errors.Is(err, confine.ErrUnsupported) {
			t.Errorf("on this system: %v", err)
		}
	}
}

func TestASignalEndsTheStart(t *testing.T) {
	o := both(t)
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_, err := o.start(ctx, func() error { return nil }, func(confine.Helper) error { t.Error("applied"); return nil })
	if !errors.Is(err, ErrStopped) {
		t.Fatal(err)
	}
	if runtime.GOOS == "linux" {
		return
	}
	sig := make(chan os.Signal, 1)
	sig <- syscall.SIGTERM
	if set, err := both(t).StartSignal(sig); set != nil || err == nil {
		t.Fatal("started after a signal")
	}
}
