package keeper

import (
	"context"
	"errors"
	"fmt"
	"io"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"

	"github.com/iRavenIO/aviary/gateway/pod"
)

// A run whose line has the channel files works on a live copy of the folder of the person (docs/adr/0026). The keeper brings the
// process in the machine that serves the folder and the Mac together. It reads nothing of what they say.

const (
	// lastLine is how long the end of a run waits for a Mac that is away. What the run wrote is in its result then.
	lastLine = 5 * time.Minute
	// partingTime is how long the Mac has to end its side after a phase came to its end.
	partingTime = 10 * time.Second
)

// copies says whether the folder of the run is a live copy.
func (l *macLine) copies() bool {
	return l.asked != nil && slices.Contains(l.asked.Channels, string(line.Files))
}

// liveFolder keeps the copy through one run.
type liveFolder struct {
	k    *Keeper
	stop context.CancelFunc
	over chan struct{} // closed when the copy beside the program has ended
}

// copy is one phase as the driver calls it: before the first program, and after its end.
func (v *liveFolder) copy(ctx context.Context, last bool) error {
	if last {
		if v.stop == nil {
			return nil // the first copy never came, so there is nothing to bring back
		}
		v.stop()
		<-v.over
		ctx, stop := context.WithCancel(ctx)
		defer stop()
		away := time.AfterFunc(lastLine, func() {
			if !v.k.gateway.line.up.Load() {
				stop()
			}
		})
		defer away.Stop()
		if v.until(ctx, link.LiveLast) != nil {
			v.note("lost", "error", "The last changes did not reach the Mac. They are in the result of the run")
			return nil // it is no fault of the run, and its result has the files
		}
		v.note("over", outcomeOK, "The last changes are on the Mac")
		return nil
	}
	if err := v.until(ctx, link.LiveFirst); err != nil {
		return fmt.Errorf("keeper: the first copy of the folder: %w", err)
	}
	v.note("begun", outcomeOK, "The folder of the run is a live copy of one on the Mac")
	beside, stop := context.WithCancel(context.Background())
	v.stop, v.over = stop, make(chan struct{})
	go func() {
		defer close(v.over)
		_ = v.until(beside, link.LiveRun) // only stop ends it
	}()
	return nil
}

// until tries a phase again until it came to its end.
func (v *liveFolder) until(ctx context.Context, phase string) error {
	g := v.k.gateway
	for wait := g.line.signing.pause; ; wait = min(2*wait, 30*time.Second) {
		for !g.line.up.Load() {
			if !pause(ctx, g.line.signing.pause) {
				return ctx.Err()
			}
		}
		began := time.Now()
		if err := v.once(ctx, phase); err == nil {
			return nil
		}
		if time.Since(began) > time.Minute {
			wait = g.line.signing.pause
		}
		if !pause(ctx, wait) {
			return ctx.Err()
		}
	}
}

// once carries the bytes between the Mac and the machine until one of them ends. nil: the phase came to its end.
func (v *liveFolder) once(ctx context.Context, phase string) error {
	mac, err := v.k.gateway.openLine()
	if err != nil {
		return err
	}
	defer func() { _ = mac.Close() }()
	if _, err := io.WriteString(mac, pod.LineHead(string(line.Files))); err != nil {
		return err
	}
	box, err := v.k.link.OpenChannel(ctx, link.FilesChannel, v.k.machine.cfg.files.id())
	if err != nil {
		return err
	}
	defer func() { _ = box.Close() }()
	defer context.AfterFunc(ctx, func() { _ = mac.Close(); _ = box.Close() })()
	if err := link.WriteMessage(box, link.Live{Path: DefaultDir, Phase: phase}); err != nil {
		return err
	}
	gone := make(chan struct{})
	go func() {
		defer close(gone)
		_, _ = io.Copy(box, mac)
		_ = box.CloseWrite()
	}()
	if _, err := io.Copy(mac, box); err != nil {
		return err
	}
	// The machine ended its side in order, and the Mac has all of it when it ends its own.
	half, is := mac.(interface{ CloseWrite() error })
	if !is {
		return errors.New("keeper: a connection to av-line has no two ends")
	}
	if err := half.CloseWrite(); err != nil {
		return err
	}
	_ = mac.SetReadDeadline(time.Now().Add(partingTime))
	<-gone
	return ctx.Err()
}

func (v *liveFolder) note(step, outcome, summary string) {
	v.k.store.observe(savedOf(run.Record{Time: time.Now(), Kind: "system", Outcome: outcome, Summary: summary,
		Attrs: map[string]any{"note": "live-folder", "step": step}}))
}
