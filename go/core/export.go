package core

import (
	"context"
	"errors"
	"io"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/core/crypt"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/recordsqlite"
)

// An export is written to the disk first and read from there. Whoever reads it slowly holds a file, and none of the
// few connections to the log that every run needs.
const (
	// mostExports and runExports are how many are open at one time, for all and for one run. mostMade is how many
	// are being written.
	mostExports = 8
	runExports  = 2
	mostMade    = 2
	// exportSilence ends an export that nobody reads on, and exportPace is the slowest reading, in bytes a second.
	// exportTime comes to it, however small the file is.
	exportSilence = time.Minute
	exportPace    = 64 << 10
	exportTime    = 10 * time.Minute
)

// ErrFaulty: the log of the run has a fault, or no end, and only force exports it.
var ErrFaulty = errors.New("core: the run has a fault or no end")

type exports struct {
	mu     sync.Mutex
	runs   map[string]int
	open   map[*Exported]bool
	count  int
	making chan struct{}
}

func (e *exports) begin(run string) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.count >= mostExports || e.runs[run] >= runExports {
		return &intake.Fault{Code: intake.CodeBusy, Message: "too many exports at one time"}
	}
	if e.runs == nil {
		e.runs, e.open = map[string]int{}, map[*Exported]bool{}
	}
	e.count++
	e.runs[run]++
	return nil
}

func (e *exports) end(run string, of *Exported) {
	e.mu.Lock()
	defer e.mu.Unlock()
	delete(e.open, of)
	e.count--
	if e.runs[run]--; e.runs[run] == 0 {
		delete(e.runs, run)
	}
}

func (e *exports) closeAll() {
	e.mu.Lock()
	var all []*Exported
	for one := range e.open {
		all = append(all, one)
	}
	e.mu.Unlock()
	for _, one := range all {
		_ = one.Close()
	}
}

// Exported is the file of a run, whole and ready to read. It closes itself when nobody reads it on.
type Exported struct {
	record.Exported
	// Size is the length of the file.
	Size int64

	file    *os.File
	content io.Reader
	quiet   *time.Timer
	silence time.Duration
	last    *time.Timer
	closed  atomic.Bool
	done    func()
}

// Read is part of [io.Reader].
func (e *Exported) Read(into []byte) (int, error) {
	if e.closed.Load() {
		return 0, os.ErrClosed
	}
	n, err := e.content.Read(into)
	if err == nil {
		// When it has run out already, the file is closed, and the next Read says so.
		e.quiet.Reset(e.silence)
	}
	return n, err
}

// Close gives the place on the disk back.
func (e *Exported) Close() error {
	if e.closed.Swap(true) {
		return nil
	}
	e.quiet.Stop()
	e.last.Stop()
	defer e.done()
	return e.file.Close()
}

// Export makes the file of a run, by section 10 of the contract, sealed first when that can be. A run of an older
// sender is written as its log stands, with the seals it had. force: also a live run, or one with a fault. The
// caller closes it.
func (c *Core) Export(ctx context.Context, run string, force bool) (*Exported, error) {
	leave, err := c.enter()
	if err != nil {
		return nil, err
	}
	defer leave()
	row, there, err := c.state.run(run)
	if err != nil {
		return nil, err
	}
	if err := c.exports.begin(run); err != nil {
		return nil, err
	}
	out := &Exported{silence: exportSilence}
	out.done = func() { c.exports.end(run, out) }
	if err := c.makeExport(ctx, out, run, row, there, force); err != nil {
		if out.file != nil {
			err = errors.Join(err, out.file.Close())
		}
		out.done()
		return nil, err
	}
	c.exports.mu.Lock()
	defer c.exports.mu.Unlock()
	c.exports.open[out] = true
	out.quiet = time.AfterFunc(out.silence, func() { _ = out.Close() })
	out.last = time.AfterFunc(exportTime+time.Duration(out.Size/exportPace)*time.Second, func() { _ = out.Close() })
	return out, nil
}

func (c *Core) makeExport(ctx context.Context, out *Exported, run string, row runRow, there, force bool) error {
	select {
	case c.exports.making <- struct{}{}:
		defer func() { <-c.exports.making }()
	case <-ctx.Done():
		return ctx.Err()
	}
	if err := c.roomBeside(0); err != nil {
		return err
	}
	file, err := os.CreateTemp(c.Dir, prefixCopy)
	if err != nil {
		return err
	}
	out.file = file
	// The file has no name from here on, so nothing is left of it after a stop. Its key is in the memory only.
	if err := os.Remove(file.Name()); err != nil {
		return err
	}
	sealed, key, err := crypt.NewWriter(&exportWriter{ctx: ctx, core: c, to: file})
	if err != nil {
		return err
	}
	defer clear(key)
	plain := &counter{to: sealed}
	export := func(w *record.Writer) (err error) {
		out.Exported, err = w.Export(ctx, run, plain, force)
		return err
	}
	if there && row.sender != c.sender {
		err = c.onCopy(ctx, row, export)
	} else {
		// The seal is refused before the first byte is written, so a second try starts a whole file.
		err = c.signed(export)
	}
	if err != nil && !force && len(out.Verdict.Faults) > 0 {
		return ErrFaulty
	}
	if err = errors.Join(err, sealed.Close()); err != nil {
		return err
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return err
	}
	content, err := crypt.NewReader(file, key)
	out.content, out.Size = content, plain.n
	return err
}

// exportWriter stops an export when its reader has left, the core stops or the room gets short. It ends well before
// the disk is full for the runs, and says nothing to them: an export must never cut a run off.
type exportWriter struct {
	ctx  context.Context
	core *Core
	to   io.Writer
}

func (w *exportWriter) Write(data []byte) (int, error) {
	if err := errors.Join(w.ctx.Err(), w.core.alive()); err != nil {
		return 0, err
	}
	if err := w.core.roomBeside(int64(len(data))); err != nil {
		return 0, err
	}
	return w.to.Write(data)
}

// roomBeside refuses what is not needed for the runs when it would leave less than twice the reserve.
func (c *Core) roomBeside(size int64) error {
	free, err := c.free()
	if err == nil && free-size < 2*c.Reserve {
		err = &intake.Fault{Code: intake.CodeUnavailable, Message: "the disk of the core has no room for this beside the runs"}
	}
	return err
}

type counter struct {
	to io.Writer
	n  int64
}

func (w *counter) Write(data []byte) (int, error) {
	n, err := w.to.Write(data)
	w.n += int64(n)
	return n, err
}

// onCopy gives f a Writer on a copy of the log of a sender before this one, which nobody changes.
func (c *Core) onCopy(ctx context.Context, row runRow, f func(*record.Writer) error) (err error) {
	if !isSender(row.sender) {
		return errors.New("core: the sender in the database is no sender")
	}
	if err := c.roomForCopy(c.path(dirSenders, row.sender, fileLog)); err != nil {
		return err
	}
	folder, err := os.MkdirTemp(c.Dir, prefixCopy)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(folder)) }()
	copied := folder + "/" + fileLog
	if err := copyDatabase(ctx, c.path(dirSenders, row.sender, fileLog), copied); err != nil {
		return err
	}
	store, err := recordsqlite.Open(copied)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, store.Close()) }()
	w, err := record.NewWriter(ctx, record.WriterOptions{Store: store, DeviceID: row.sender,
		Keys:  func() ([]record.Signer, error) { return nil, ErrOldSender },
		Clock: func() int64 { return c.Now().UnixMicro() }})
	if err != nil {
		return err
	}
	return f(w)
}
