// Package podmode is the start of a gateway helper in the keeper pod of a
// cluster run: over named sockets
// in place of inherited descriptors, and closed in by a system call filter in
// place of a sandbox profile.
//
// A helper is in this mode when --pair-dir is given. On a Mac the daemon
// never gives it, and a helper that gets it there refuses to start.
package podmode

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"math"
	"os"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/confine"
	"github.com/iRavenIO/aviary/gateway/internal/pairsock"
)

// dirFlag chooses the mode.
const dirFlag = "pair-dir"

// openWait is how long a helper waits for the other parts of its pod. The
// containers of a pod start one after another, each after its image is there.
const openWait = 2 * time.Minute

// ErrStopped says that the start was ended by a signal.
var ErrStopped = errors.New("stopped before the start was complete")

// Options are the flags of this mode.
type Options struct {
	self pairsock.Party
	dir  string
	uids map[pairsock.Party]*uint64
}

// Register adds the flags of helper self to fs.
func Register(fs *flag.FlagSet, self pairsock.Party) *Options {
	o := &Options{self: self, uids: map[pairsock.Party]*uint64{}}
	fs.StringVar(&o.dir, dirFlag, "", "in a cluster's keeper pod: the folder that holds one folder per pair")
	for _, p := range pairsock.Peers(self) {
		o.uids[p] = fs.Uint64(uidFlag(p), 0, "in a keeper pod: the user of "+string(p))
	}
	return o
}

func uidFlag(p pairsock.Party) string { return string(p) + "-uid" }

// On says whether --pair-dir was given.
func (o *Options) On() bool { return o != nil && o.dir != "" }

// Check looks at the flags after fs was parsed. The two ways to start do not
// mix, and every part has a user of its own that is not root.
func (o *Options) Check(fs *flag.FlagSet) error { return o.check(fs, os.Geteuid()) }

func (o *Options) check(fs *flag.FlagSet, self int) error {
	var given, inherited, users bool
	fs.Visit(func(f *flag.Flag) {
		given = given || f.Name == dirFlag
		inherited = inherited || strings.HasSuffix(f.Name, "-fd")
		users = users || strings.HasSuffix(f.Name, "-uid")
	})
	if !given {
		if users {
			return fmt.Errorf("the users of other parts need --%s", dirFlag)
		}
		return nil
	}
	if o.dir == "" {
		return fmt.Errorf("--%s is empty", dirFlag)
	}
	if inherited {
		return fmt.Errorf("--%s and inherited descriptors do not go together", dirFlag)
	}
	if self <= 0 {
		return errors.New("a helper in a pod does not run as root")
	}
	seen := map[uint64]string{uint64(self): "this helper"}
	for _, p := range pairsock.Peers(o.self) {
		uid := *o.uids[p]
		if uid == 0 && o.optional(p) {
			continue
		}
		if uid == 0 || uid >= math.MaxUint32 {
			return fmt.Errorf("--%s must name a user other than root", uidFlag(p))
		}
		if other, ok := seen[uid]; ok {
			return fmt.Errorf("--%s: %s has the same user", uidFlag(p), other)
		}
		seen[uid] = string(p)
	}
	return nil
}

// optional says whether a run can have no such part. Only some runs have a line to a Mac.
func (o *Options) optional(p pairsock.Party) bool {
	return o.self == pairsock.Injector && p == pairsock.Line
}

// Start opens the helper's named sockets and then closes the helper in.
// Whatever the helper reads from a file at its start must be read before.
// When it returns nil the filter is on every thread and nothing has been
// read from any socket. After an error the helper must end.
func (o *Options) Start(ctx context.Context) (*pairsock.Set, error) {
	return o.start(ctx, confine.Supported, confine.Apply)
}

func (o *Options) start(ctx context.Context, supported func() error, apply func(confine.Helper) error) (*pairsock.Set, error) {
	// Asked first, so a helper that cannot close itself in touches nothing.
	if err := supported(); err != nil {
		return nil, err
	}
	cfg := pairsock.Config{Base: o.dir, Self: o.self, UIDs: map[pairsock.Party]uint32{
		o.self: uint32(os.Geteuid()),
	}}
	for p, uid := range o.uids {
		if *uid == 0 && o.optional(p) {
			continue
		}
		cfg.UIDs[p] = uint32(*uid)
	}
	wait, cancel := context.WithTimeout(ctx, openWait)
	defer cancel()
	set, err := pairsock.Open(wait, cfg)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ErrStopped
		}
		return nil, fmt.Errorf("--%s: %w", dirFlag, err)
	}
	if err := apply(confine.Helper("av-" + string(o.self))); err != nil {
		set.Close()
		return nil, err
	}
	return set, nil
}

// StartSignal is Start for a helper that gets its signals on a channel. A
// signal during the start ends it with ErrStopped.
func (o *Options) StartSignal(sig <-chan os.Signal) (*pairsock.Set, error) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done, ended := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(ended)
		select {
		case <-sig:
			cancel()
		case <-done:
		}
	}()
	set, err := o.Start(ctx)
	close(done)
	<-ended
	if err == nil && ctx.Err() != nil {
		// The signal was taken here, so nobody else will see it.
		set.Close()
		return nil, ErrStopped
	}
	return set, err
}
