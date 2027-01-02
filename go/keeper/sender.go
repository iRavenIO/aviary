package keeper

import (
	"context"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

// ErrCore says that the core does not take the records of this keeper, and never will. The run ends then. The
// *intake.Fault under it tells why: `restored`, `gone`, `old-keeper` and so on.
var ErrCore = errors.New("keeper: the core refuses this keeper")

// Core is the wire to the core: an *intake.Client.
type Core interface {
	Hello(ctx context.Context, h intake.Hello) (intake.Welcome, error)
	Send(ctx context.Context, b intake.Batch) (intake.Taken, error)
	PutFile(ctx context.Context, kind, name string, content io.Reader) (intake.File, error)
	Files(ctx context.Context) ([]intake.File, error)
	OpenFile(ctx context.Context, kind, name string) (io.ReadCloser, error)
	OpenUpload(ctx context.Context, name string, size int64, digest string) (io.ReadCloser, error)
	DropUpload(ctx context.Context, name string, size int64, digest string) error
	SignKeys(ctx context.Context, request intake.KeyRequest) ([]byte, error)
}

const (
	askWait   = 30 * time.Second // for one answer of the core
	fileWait  = time.Minute      // for the next bytes of a file, and for the answer after the last ones
	mostWait  = 5 * time.Second  // between two tries
	stallWait = 2 * time.Minute  // at the end, for any progress
)

// sender gives the spool and the files of the run to the core, in order, and learns from it whether the run may
// go on.
type sender struct {
	core  Core
	store *store
	// refused is called once when the core has said its last word.
	refused func(error)

	first   sync.Once
	greeted chan struct{}
	hello   intake.Welcome

	over chan struct{}
	why  error

	moves atomic.Int64 // grows with everything that the core takes

	mu    sync.Mutex
	files []*upload
}

// upload is a file for the core. It has its place between the records: a result comes before the end marker.
type upload struct {
	intake.File
	path  string
	after int64 // the newest record when it was made
	sent  bool
	no    error // the core does not take it
}

func newSender(c Core, s *store, refused func(error)) *sender {
	return &sender{core: c, store: s, refused: refused, greeted: make(chan struct{}), over: make(chan struct{})}
}

// welcome waits for the core's first answer.
func (s *sender) welcome(ctx context.Context) (intake.Welcome, error) {
	select {
	case <-s.greeted:
		return s.hello, nil
	case <-s.over:
		return intake.Welcome{}, s.why
	case <-ctx.Done():
		return intake.Welcome{}, fmt.Errorf("keeper: the core does not answer: %w", ctx.Err())
	}
}

// upload puts a file into the row. It stays at path until the keeper ends. A second one with the name takes the
// place of the first.
func (s *sender) upload(kind, name, path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	sum := sha512.New384()
	n, err := io.Copy(sum, f)
	if err != nil {
		return err
	}
	_, last, _, _ := s.store.spool.state()
	u := &upload{path: path, after: last, File: intake.File{Kind: kind, Name: name, Size: n, SHA384: hex.EncodeToString(sum.Sum(nil))}}
	s.mu.Lock()
	s.files = append(slices.DeleteFunc(s.files, func(o *upload) bool { return o.Kind == kind && o.Name == name }), u)
	s.mu.Unlock()
	s.store.spool.touch()
	return nil
}

// emptied waits until the core has taken or refused every file that is in the row.
func (s *sender) emptied(ctx context.Context) error {
	for s.due() != nil {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-s.over:
			return s.why
		case <-time.After(50 * time.Millisecond):
		}
	}
	return nil
}

// due gives the next file that the core does not have.
func (s *sender) due() *upload {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, u := range s.files {
		if !u.sent && u.no == nil {
			return u
		}
	}
	return nil
}

// run sends until ctx ends or the core refuses for good.
func (s *sender) run(ctx context.Context) {
	greet, tries := true, 0
	for ctx.Err() == nil {
		var err error
		if greet {
			err = s.greet(ctx)
		} else {
			err = s.send(ctx)
		}
		var f *intake.Fault
		switch {
		case err == nil:
			if !greet {
				tries = 0 // a welcome alone is no progress
			}
			greet = false
			continue
		case errors.Is(err, errLost):
			s.end(err)
			return
		case !errors.As(err, &f):
			greet = true // nobody knows what the core did: it says so itself
		case f.Code == intake.CodeHello, f.Code == intake.CodeGap:
			if first := tries == 0; !greet && first {
				greet, tries = true, 1
				continue
			}
			greet = true
		case f.Code == intake.CodeUnavailable, f.Code == intake.CodeBusy, f.Code == intake.CodeCut:
		default:
			s.end(err)
			return
		}
		tries++
		select {
		case <-ctx.Done():
		case <-time.After(min(100*time.Millisecond<<min(tries, 10), mostWait)):
		}
	}
}

// errLost is a fault of the two ends that no second try repairs.
var errLost = errors.New("the core and the spool do not agree")

func (s *sender) end(err error) {
	s.why = fmt.Errorf("%w: %w", ErrCore, err)
	close(s.over)
	s.refused(s.why)
}

func (s *sender) ack(position int64) error {
	before, _, _, _ := s.store.spool.state()
	if err := s.store.spool.ack(position); err != nil {
		return fmt.Errorf("%w: %w", errLost, err)
	}
	if position > before {
		s.moves.Add(1)
	}
	s.store.look()
	return nil
}

func (s *sender) greet(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, askWait)
	defer cancel()
	acked, _, _, _ := s.store.spool.state()
	w, err := s.core.Hello(ctx, intake.Hello{Spool: s.store.spool.name, Acknowledged: acked})
	if err != nil {
		return err
	}
	if err := s.ack(w.Position); err != nil {
		return err
	}
	if err := s.compare(ctx); err != nil {
		return err
	}
	s.store.set(func() { s.store.cut = w.Cut })
	s.first.Do(func() {
		s.hello = w
		close(s.greeted)
	})
	return nil
}

// compare finds the files that the core confirmed and does not have: it may have been restored.
func (s *sender) compare(ctx context.Context) error {
	s.mu.Lock()
	all := slices.Clone(s.files)
	s.mu.Unlock()
	if len(all) == 0 {
		return nil
	}
	there, err := s.core.Files(ctx)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, u := range all {
		u.sent = slices.Contains(there, u.File)
	}
	return nil
}

func (s *sender) send(ctx context.Context) error {
	acked, last, _, moved := s.store.spool.state()
	u := s.due()
	switch {
	case u != nil && acked >= u.after:
		return s.sendFile(ctx, u)
	case u != nil:
		last = u.after
	case acked == last:
		select {
		case <-moved:
		case <-ctx.Done():
		}
		return nil
	}
	position, items, err := s.store.spool.next(last)
	if err != nil {
		return fmt.Errorf("%w: %w", errLost, err)
	}
	ctx, cancel := context.WithTimeout(ctx, askWait)
	defer cancel()
	taken, err := s.core.Send(ctx, intake.Batch{Spool: s.store.spool.name, First: position, Items: items})
	var f *intake.Fault
	if errors.As(err, &f) {
		// The core can have taken a part. A gap says how far it is, which can be less than what it confirmed: the
		// next hello finds that.
		if f.Position > acked {
			if err := s.ack(f.Position); err != nil {
				return err
			}
		}
		s.cutBy(f)
	}
	if err != nil {
		return err
	}
	if taken.Position <= acked {
		return errors.New("keeper: the core took nothing and says nothing of it") // the next hello tells how far it is
	}
	if err := s.ack(taken.Position); err != nil {
		return err
	}
	s.store.set(func() { s.store.cut = taken.Cut })
	return nil
}

func (s *sender) cutBy(f *intake.Fault) {
	if f.Code != intake.CodeCut {
		return
	}
	s.store.set(func() {
		if s.store.cut == "" {
			s.store.cut = intake.CutFull
		}
	})
}

func (s *sender) sendFile(ctx context.Context, u *upload) error {
	from, err := os.Open(u.path)
	if err != nil {
		s.settled(u, err)
		return nil
	}
	defer func() { _ = from.Close() }()
	got, err := putFile(ctx, s.core, u.Kind, u.Name, from, func() { s.moves.Add(1) })
	var f *intake.Fault
	switch {
	case err == nil && got != u.File:
		s.settled(u, fmt.Errorf("%w: it has another content of %s", errLost, u.Name))
	case err == nil:
		s.settled(u, nil)
	case errors.As(err, &f) && (f.Code == intake.CodeRefused || f.Code == intake.CodeMalformed || f.Code == intake.CodeCut):
		// The records go on. With a full quota too: the end of the run must not wait for a file that has no room.
		s.cutBy(f)
		s.settled(u, err)
	default:
		return err
	}
	return nil
}

func (s *sender) settled(u *upload, err error) {
	s.mu.Lock()
	u.sent, u.no = err == nil, err
	s.mu.Unlock()
	s.store.spool.touch()
}

// putFile gives a file to the core, however long that takes, as long as its bytes go. moved hears of each step.
func putFile(ctx context.Context, c Core, kind, name string, from io.Reader, moved func()) (intake.File, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	late := time.AfterFunc(fileWait, cancel)
	defer late.Stop()
	return c.PutFile(ctx, kind, name, reads{from, func() {
		moved()
		late.Reset(fileWait)
	}})
}

// reads tells of each read. It hides that from is a file: the bytes must come through here.
type reads struct {
	from io.Reader
	told func()
}

func (r reads) Read(b []byte) (int, error) {
	n, err := r.from.Read(b)
	if n > 0 {
		r.told()
	}
	return n, err
}

// flush waits until the core has everything, as long as it goes on taking something.
func (s *sender) flush(ctx context.Context, stall time.Duration) error {
	seen, since := s.moves.Load(), time.Now()
	look := time.NewTicker(min(stall/4, time.Second))
	defer look.Stop()
	for {
		if now := s.moves.Load(); now != seen {
			seen, since = now, time.Now()
		} else if time.Since(since) > stall {
			return errors.New("keeper: the core takes nothing any more")
		}
		acked, last, _, moved := s.store.spool.state()
		if acked == last && s.due() == nil {
			return nil
		}
		select {
		case <-moved:
		case <-look.C:
		case <-s.over:
			return s.why
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// fault says what the core does not have. A run that has not begun in the log has no files there.
func (s *sender) fault(started bool) error {
	if acked, last, _, _ := s.store.spool.state(); acked < last {
		return fmt.Errorf("keeper: the core does not have the last %d records of the run", last-acked)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, u := range s.files {
		if started && !u.sent {
			return errors.Join(fmt.Errorf("keeper: the core does not have the file %s of the run", u.Name), u.no)
		}
	}
	return nil
}
