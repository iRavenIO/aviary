package core

import (
	"context"
	"errors"
	"io"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

// An upload comes in parts, and between two of them its client may have lost the connection. What has come is one encrypted
// file on its way to the store, whose key only this process has. So a core that starts again begins the upload at 0.

const (
	// uploadIdle is how long the next part may take. A run waits as long for its files.
	uploadIdle = 5 * time.Minute
	// mostUploads and personUploads are how many uploads may be on their way, in all and from one person.
	mostUploads   = 64
	personUploads = 16
)

// Why a part of an upload is not taken.
var (
	ErrPosition = errors.New("core: the part does not begin where the last one ended")
	ErrDigest   = errors.New("core: the upload is not the one that the request declares, and begins again")
	ErrTooLong  = errors.New("core: the upload is longer than the request declares, and begins again")
	ErrNoRoom   = errors.New("core: the run has no room for the upload")
	// ErrClosed: the core is ending, so it takes no further part.
	ErrClosed = errClosed
	errIdle   = errors.New("core: no more parts of an upload came")
	errMany   = &intake.Fault{Code: intake.CodeBusy, Message: "too many uploads are on their way"}
)

type uploads struct {
	mu   sync.Mutex
	open map[string]*upload // by the run
	idle time.Duration      // in place of uploadIdle, for a test
}

type upload struct {
	want intake.File
	to   *io.PipeWriter
	// turn is held by the part that is being taken. The rest belongs to it.
	turn     chan struct{}
	received atomic.Int64
	limit    *time.Timer
	done     chan struct{}
	err      error // set before done is closed
}

// Upload takes the next part of a file that the request of a run declares; want has its name, size and digest, and who
// sends it. at is where the part begins. last is asked when all is there, right before it counts. received is how much there
// is now, and the upload is complete when that is all of it.
//
// What came before a connection broke counts: the next part begins after it.
func (c *Core) Upload(ctx context.Context, run string, want intake.File, at int64, part io.Reader, last func() error) (received int64, err error) {
	leave, err := c.enter()
	if err != nil {
		return 0, err
	}
	defer leave()
	want.Kind = intake.FileUpload
	if err := intake.CheckName(want.Name); err != nil {
		return 0, err
	}
	origin, err := c.origin(ctx, run)
	if err != nil {
		return 0, err
	}
	c.mu.Lock()
	_, err = c.ensure(context.WithoutCancel(ctx), run, origin)
	c.mu.Unlock()
	if err != nil {
		return 0, err
	}
	u, err := c.uploading(run, want, at)
	if err != nil {
		return 0, err
	}
	if u == nil {
		received, err = c.uploaded(run, want)
		if err == nil {
			err = ErrPosition
		}
		return received, err
	}
	select {
	case u.turn <- struct{}{}:
	case <-ctx.Done():
		return 0, ctx.Err()
	}
	defer func() { <-u.turn }()
	select {
	case <-u.done:
		// The part before this one ended it, well or not.
		received, err = c.uploaded(run, want)
		return received, errors.Join(ErrPosition, err)
	default:
	}
	if at != u.received.Load() {
		return u.received.Load(), ErrPosition
	}
	u.limit.Stop()
	defer u.limit.Reset(c.uploads.time())
	return u.take(part, last, c.stopped)
}

func (u *uploads) time() time.Duration {
	if u.idle > 0 {
		return u.idle
	}
	return uploadIdle
}

// take passes a part on. From the moment the core begins to end, nothing more of it is kept and the upload is removed; a
// part that is being written at that moment is done with before Close returns, since its call has entered the core.
func (u *upload) take(part io.Reader, last func() error, stopped <-chan struct{}) (int64, error) {
	buffer := make([]byte, 64<<10)
	for {
		// One byte more than there may be shows that it is too long.
		n, err := part.Read(buffer[:min(int64(len(buffer)), u.want.Size-u.received.Load()+1)])
		select {
		case <-stopped:
			return u.end(errClosed)
		default:
		}
		if int64(n) > u.want.Size-u.received.Load() {
			return u.end(ErrTooLong)
		}
		if n > 0 {
			if _, err := u.to.Write(buffer[:n]); err != nil {
				return u.end(err)
			}
			u.received.Add(int64(n))
		}
		switch {
		case err != nil && err != io.EOF:
			return u.received.Load(), err
		case err == io.EOF && u.received.Load() < u.want.Size:
			return u.received.Load(), nil
		case err == io.EOF:
			if err := last(); err != nil {
				return u.end(err)
			}
			return u.end(nil)
		}
	}
}

// end gives the upload its end, waits for it and says what came of it.
func (u *upload) end(why error) (int64, error) {
	_ = u.to.CloseWithError(why)
	<-u.done
	switch {
	case u.err == nil:
		return u.received.Load(), nil
	case errors.Is(u.err, errQuota):
		return 0, ErrNoRoom
	case why != nil && !errors.Is(why, u.err):
		return 0, errors.Join(why, u.err)
	}
	return 0, u.err
}

// uploading finds the upload of a run, and begins one at 0. Nil: there is none that this part belongs to.
func (c *Core) uploading(run string, want intake.File, at int64) (*upload, error) {
	c.uploads.mu.Lock()
	defer c.uploads.mu.Unlock()
	if u := c.uploads.open[run]; u != nil {
		if there := u.want; there.Name != want.Name || there.Size != want.Size || there.SHA384 != want.SHA384 {
			return nil, errors.New("core: a run has one upload")
		}
		return u, nil
	}
	if at != 0 {
		return nil, nil
	}
	if received, err := c.uploaded(run, want); err != nil || received > 0 {
		return nil, err
	}
	mine := 0
	for _, u := range c.uploads.open {
		if u.want.By == want.By {
			mine++
		}
	}
	if len(c.uploads.open) >= mostUploads || mine >= personUploads {
		return nil, errMany
	}
	from, to := io.Pipe()
	u := &upload{want: want, to: to, turn: make(chan struct{}, 1), done: make(chan struct{})}
	u.limit = time.AfterFunc(c.uploads.time(), func() { _ = to.CloseWithError(errIdle) })
	if c.uploads.open == nil {
		c.uploads.open = map[string]*upload{}
	}
	c.uploads.open[run] = u
	// The caller has entered, so Close still waits for him and begins to wait for these after him.
	c.working.Go(func() {
		select {
		case <-c.stopped:
			_ = to.CloseWithError(errClosed)
		case <-u.done:
		}
	})
	c.working.Go(func() {
		file := intake.File{Kind: want.Kind, Name: want.Name, By: want.By}
		_, err := c.store(run, file, "", from, true, func(file intake.File) error {
			if file.Size != want.Size || file.SHA384 != want.SHA384 {
				return ErrDigest
			}
			return nil
		}, func(runRow) error { return nil })
		c.uploads.mu.Lock()
		delete(c.uploads.open, run)
		c.uploads.mu.Unlock()
		u.err = err
		u.limit.Stop()
		if err == nil {
			err = io.ErrClosedPipe
		}
		_ = from.CloseWithError(err)
		close(u.done)
	})
	return u, nil
}

// Uploaded says how much of a declared upload is there.
func (c *Core) Uploaded(_ context.Context, run string, want intake.File) (int64, error) {
	leave, err := c.enter()
	if err != nil {
		return 0, err
	}
	defer leave()
	c.uploads.mu.Lock()
	u := c.uploads.open[run]
	c.uploads.mu.Unlock()
	if u != nil {
		return u.received.Load(), nil
	}
	if _, there, err := c.state.run(run); err != nil || !there {
		return 0, err
	}
	return c.uploaded(run, want)
}

// uploaded is the size of the upload when it is in the store, and 0 otherwise.
func (c *Core) uploaded(run string, want intake.File) (int64, error) {
	files, err := c.list(run)
	if err != nil {
		return 0, err
	}
	for _, file := range files {
		if file.Kind == intake.FileUpload && file.Name == want.Name && file.Size == want.Size && file.SHA384 == want.SHA384 {
			return file.Size, nil
		}
	}
	return 0, nil
}

// DropUpload is part of [intake.Backend]. A client may still ask for its upload while the run waits, so nothing goes before
// the run has begun. A record alone does not say that: a keeper writes some while it prepares.
func (c *Core) DropUpload(ctx context.Context, from intake.Keeper, want intake.File) error {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	if _, err := c.admitted(from, ""); err != nil {
		return c.told(from, err)
	}
	if known, _, err := c.inLog(ctx, from.Run); err != nil {
		return c.told(from, err)
	} else if !known.Started {
		return &intake.Fault{Code: intake.CodeRefused, Message: "an upload goes after the start marker"}
	}
	// One that is gone already is not a fault: the answer to the first call may be lost.
	_, _, err = c.takeAway(from.Run, func(o object) bool {
		return o.Kind == intake.FileUpload && o.Name == want.Name && o.Size == want.Size && o.SHA384 == want.SHA384
	}, "")
	return c.told(from, err)
}
