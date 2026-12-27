package keeper

import (
	"context"
	"errors"
	"io"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/run"
)

// filesWait is how long a keeper waits for the files that a client sends through the core. After it the run has failed.
const filesWait = 10 * time.Minute

// uploaded is the upload that the request declares, nil when its files come in no other way.
func uploaded(r run.Request) *run.FilesInput {
	if in := r.Inputs; in != nil && in.Files != nil && in.Files.Kind == run.KindArchive {
		return in.Files
	}
	return nil
}

// fetchFiles gets the upload of the run from the core and gives it to the driver, which holds size and digest against
// the request once more. It asks until it has it, for as long as the run waits; the driver ends a run that waited too
// long. After the start marker it tells the core to take the upload away.
func (k *Keeper) fetchFiles(ctx context.Context, files run.FilesInput) {
	name := string(run.InputFiles)
	if !k.in(ctx, run.Waiting) {
		return
	}
	for wait := 100 * time.Millisecond; ; wait = min(2*wait, mostWait) {
		err := k.takeFiles(ctx, files)
		if err == nil {
			break
		}
		if r, _ := k.driver.Run(); r.State != run.Waiting {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
	// The core refuses this before it has the start marker.
	if !k.in(ctx, run.Running) {
		return
	}
	for wait := 100 * time.Millisecond; ; wait = min(2*wait, mostWait) {
		ask, cancel := context.WithTimeout(ctx, askWait)
		err := k.cfg.Core.DropUpload(ask, name, files.Bytes, files.Digest)
		cancel()
		if r, _ := k.driver.Run(); err == nil || r.State.Ended() {
			return // what is left there goes at the end of the run
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

// in waits until the run is in the state. False: it will not be.
func (k *Keeper) in(ctx context.Context, state run.State) bool {
	for {
		r, changed := k.driver.Run()
		switch {
		case r.State == state:
			return true
		case r.State.Ended() || state == run.Waiting && r.State != run.Preparing:
			return false
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return false
		}
	}
}

// takeFiles reads the upload once. After a break it goes on where the driver is.
func (k *Keeper) takeFiles(ctx context.Context, files run.FilesInput) error {
	at, err := k.driver.Input(run.InputFiles)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	// A core that says nothing does not hold the keeper.
	still := time.AfterFunc(fileWait, cancel)
	defer still.Stop()
	from, err := k.cfg.Core.OpenUpload(ctx, string(run.InputFiles), files.Bytes, files.Digest)
	if err != nil {
		return err
	}
	defer func() { _ = from.Close() }()
	if by, known := intake.SenderOf(from); known {
		k.machine.sentBy(run.Actor{Kind: by.Kind, ID: by.ID, VouchedBy: by.VouchedBy})
	}
	position := at.ReceivedBytes
	if _, err := io.CopyN(io.Discard, from, position); err != nil {
		return err
	}
	part := make([]byte, min(k.cfg.Limits.PartBytes, files.Bytes+1))
	for {
		still.Reset(fileWait)
		n, err := io.ReadFull(from, part)
		if n > 0 {
			said, put := k.driver.PutInput(ctx, run.InputFiles, position, part[:n])
			if put != nil {
				return put
			}
			position = said.ReceivedBytes
		}
		switch {
		case err == nil:
			continue
		case !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF):
			return err
		case position != files.Bytes:
			return errors.New("keeper: the upload ended before its declared size")
		}
		return nil
	}
}
