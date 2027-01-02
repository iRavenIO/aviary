package keeper

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	// checkpointEvery is the time between two checkpoints.
	checkpointEvery = 5 * time.Minute
	// checkpointPart is the part of the time that a run is read for checkpoints at most: a folder that takes a minute
	// to read gets one every 20 minutes.
	checkpointPart = 20
	// A file that shrinks or goes away while it is read spoils a checkpoint. It is tried this often, with a pause.
	checkpointTries = 3
	checkpointPause = 10 * time.Second
)

// checkpoints gives the core the changes of a run while its program works, so that a lost machine does not take all of
// them along (ADR 0023). The program is never stopped for it, so the files are not all from one moment.
type checkpoints struct {
	every, pause time.Duration // 0: as above
	dir          string
	core         Core
	record       func(context.Context, run.Record) error
}

// run works until ctx ends.
func (c checkpoints) run(ctx context.Context, files *machineFiles) {
	every, last := cmp.Or(c.every, checkpointEvery), ""
	for wait := every; ; {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		began := time.Now()
		now, err := c.one(ctx, files, last)
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			_ = c.record(ctx, run.Record{
				Kind: "system", Outcome: "error", Summary: "A checkpoint of the changes was not kept",
				Attrs: map[string]any{"act": "move", "direction": "out", "via": "result", "path": DefaultDir, "reason": whyNot(err)},
			})
		} else {
			last = now
		}
		wait = max(every, (checkpointPart-1)*time.Since(began))
	}
}

// whyNot is for people. What a guest says in its own words stays out of it.
func whyNot(err error) string {
	var said *link.FailedError
	var f *intake.Fault
	switch {
	case errors.Is(err, errQuota), errors.As(err, &said) && said.Code == link.FailedTooLarge:
		return fmt.Sprintf("the changes are larger than %d bytes", int64(intake.MaxCheckpoint))
	case errors.As(err, &said) && said.Code == link.FailedChanged:
		return "the files changed while they were read"
	case errors.As(err, &said):
		return "the machine did not give its changes"
	case errors.As(err, &f):
		return "the core did not take it: " + f.Message
	}
	return "the changes did not come through"
}

// one makes one checkpoint and gives its digest. One with the digest last is not sent again.
func (c checkpoints) one(ctx context.Context, files *machineFiles, last string) (string, error) {
	path := filepath.Join(c.dir, "checkpoint")
	defer func() { _ = os.Remove(path) }()
	var part run.ResultPart
	var at time.Time
	for try := 1; ; try++ {
		at = time.Now()
		err := files.checkpoint(ctx, func(name run.PartName, r io.Reader) (err error) {
			part, err = keep(path, name, r, intake.MaxCheckpoint)
			return err
		})
		if err == nil {
			break
		}
		var said *link.FailedError
		if try == checkpointTries || !errors.As(err, &said) || said.Code != link.FailedChanged {
			return "", err
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(cmp.Or(c.pause, checkpointPause)):
		}
	}
	if part.Digest == last {
		return last, nil
	}
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	got, err := putFile(ctx, c.core, intake.FileResult, intake.CheckpointName(at), f, func() {})
	if err != nil {
		return "", err
	}
	if "sha384:"+got.SHA384 != part.Digest {
		return "", fmt.Errorf("%w: it has another content of a checkpoint", errLost)
	}
	return part.Digest, nil
}
