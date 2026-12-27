package keeper

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// The items of a request are at most this large together. What is left is for the frame around them.
const maxItems = intake.MaxBatch - 1024

var (
	errFull  = errors.New("keeper: the spool is full")
	errLarge = errors.New("keeper: a record is too large for the core")
)

// saved is one item as it is in the spool: a line of JSON. The package intake has no form of it for a disk.
type saved struct {
	Position int64         `json:"n"`
	Type     string        `json:"type"`
	Event    *savedEvent   `json:"event,omitempty"`
	Start    *record.Start `json:"start,omitempty"`
	Actor    *record.Actor `json:"actor,omitempty"`
	End      *record.End   `json:"end,omitempty"`
	Loss     *record.Loss  `json:"loss,omitempty"`
}

type savedEvent struct {
	Kind      string          `json:"kind"`
	Origin    string          `json:"origin"`
	Trust     string          `json:"trust"`
	Outcome   string          `json:"outcome"`
	Summary   string          `json:"summary"`
	Ts        int64           `json:"ts"`
	EndTs     *int64          `json:"end_ts,omitempty"`
	ToolUseID *string         `json:"tool_use_id,omitempty"`
	Attrs     json.RawMessage `json:"attrs,omitempty"`
}

func (s saved) item() (intake.Item, error) {
	i := intake.Item{Kind: s.Type, Loss: s.Loss}
	switch {
	case s.Event != nil:
		e := s.Event
		i.Event = record.Event{
			Kind: e.Kind, Origin: e.Origin, Trust: e.Trust, Outcome: e.Outcome, Summary: e.Summary,
			Ts: e.Ts, EndTs: e.EndTs, ToolUseID: e.ToolUseID, Actor: s.Actor,
		}
		if len(e.Attrs) > 0 {
			attrs, err := record.ParsePlain(e.Attrs, maxItems)
			if err != nil {
				return i, err
			}
			i.Event.Attrs = attrs
		}
	case s.Start != nil && s.Actor != nil:
		i.Start, i.Actor = *s.Start, *s.Actor
	case s.End != nil:
		i.End = *s.End
	}
	return i, nil
}

// spool keeps the items in files until the core has them. An item is safe when append returned: it is on
// the disk then. The files are never larger together than max and a reserve for what the keeper itself has
// to say at the end. A spool belongs to one start of one keeper and is not opened again: a keeper that
// comes later has a spool and a number of its own (go/core/SPEC.md, section 3).
type spool struct {
	dir  string
	name string
	max  int64

	open    func(path string) (spoolFile, error)
	writing sync.Mutex // one append at a time. Nothing that only asks waits for the disk

	mu       sync.Mutex
	segments []*segment
	waiting  []queued // what the core does not have yet
	last     int64
	acked    int64
	size     int64
	closed   bool
	moved    chan struct{} // closed and made anew with every change
}

// spoolFile is the part of an *os.File that is used.
type spoolFile interface {
	io.ReaderAt
	io.WriterAt
	Sync() error
	Close() error
}

type segment struct {
	path       string
	file       spoolFile
	size, last int64
}

type queued struct {
	in       *segment
	at, size int64
	since    time.Time
}

func newSpool(dir string, max int64) (*spool, error) {
	if err := os.Mkdir(dir, 0o700); err != nil {
		return nil, fmt.Errorf("keeper: this spool was used before: %w", err)
	}
	var name [16]byte
	if _, err := rand.Read(name[:]); err != nil {
		return nil, err
	}
	open := func(path string) (spoolFile, error) {
		return os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_RDWR, 0o600)
	}
	return &spool{open: open, dir: dir, name: hex.EncodeToString(name[:]), max: max, moved: make(chan struct{})}, nil
}

// append gives s its position and returns when it is on the disk. own is for what the keeper itself says,
// which may use the reserve.
func (p *spool) append(s saved, own bool) (int64, error) {
	item, err := s.item()
	if err == nil {
		var n int
		if n, err = item.Size(); err == nil && n > maxItems {
			err = errLarge
		}
	}
	if err != nil {
		return 0, err
	}
	p.writing.Lock()
	defer p.writing.Unlock()
	p.mu.Lock()
	s.Position = p.last + 1
	total, closed := p.size, p.closed
	var to *segment
	if n := len(p.segments); n > 0 && p.segments[n-1].size < p.max/8 {
		to = p.segments[n-1]
	}
	p.mu.Unlock()
	line, err := json.Marshal(s)
	if err != nil {
		return 0, err
	}
	line = append(line, '\n')
	limit := p.max
	if own {
		limit += limit / 16
	}
	switch {
	case closed:
		return 0, os.ErrClosed
	case total+int64(len(line)) > limit:
		return 0, errFull
	}
	if to == nil {
		if to, err = p.grow(s.Position); err != nil {
			return 0, err
		}
	}
	if _, err = to.file.WriteAt(line, to.size); err == nil { // over a part of a line that an error left
		err = to.file.Sync()
	}
	if err != nil {
		return 0, err
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.waiting = append(p.waiting, queued{to, to.size, int64(len(line)), time.Now()})
	to.size, to.last = to.size+int64(len(line)), s.Position
	p.size, p.last = p.size+int64(len(line)), s.Position
	p.change()
	return s.Position, nil
}

// grow begins the next file.
func (p *spool) grow(first int64) (*segment, error) {
	path := filepath.Join(p.dir, fmt.Sprintf("%016d.jsonl", first))
	f, err := p.open(path)
	if err != nil {
		return nil, err
	}
	if err := syncFolder(p.dir); err != nil {
		_ = f.Close()
		return nil, err
	}
	s := &segment{path: path, file: f}
	p.mu.Lock()
	p.segments = append(p.segments, s)
	p.mu.Unlock()
	return s, nil
}

func syncFolder(path string) error {
	d, err := os.Open(path)
	if err != nil {
		return err
	}
	return errors.Join(d.Sync(), d.Close())
}

func (p *spool) change() {
	close(p.moved)
	p.moved = make(chan struct{})
}

// touch wakes who waits for a change.
func (p *spool) touch() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.change()
}

// next reads the oldest items up to a position that fit into one request, and gives the position of the first.
func (p *spool) next(upTo int64) (int64, []intake.Item, error) {
	p.mu.Lock()
	first := p.acked + 1
	waiting := p.waiting[:min(int64(len(p.waiting)), intake.MaxItems, upTo-p.acked)]
	p.mu.Unlock()
	var out []intake.Item
	total, marks, beats := 0, 0, 0
	for _, e := range waiting {
		b := make([]byte, e.size)
		if _, err := e.in.file.ReadAt(b, e.at); err != nil {
			return 0, nil, fmt.Errorf("keeper: the spool cannot be read: %w", err)
		}
		var s saved
		if err := json.Unmarshal(b, &s); err != nil {
			return 0, nil, fmt.Errorf("keeper: the spool is damaged: %w", err)
		}
		i, err := s.item()
		if err != nil {
			return 0, nil, fmt.Errorf("keeper: the spool is damaged: %w", err)
		}
		n, err := i.Size()
		if err != nil {
			return 0, nil, err
		}
		if i.Kind != intake.ItemEvent {
			marks++
		}
		if i.Kind == intake.ItemHeartbeat {
			beats++
		}
		if total += n; total > maxItems || marks > intake.MaxMarks || beats > intake.MaxBeats {
			break
		}
		out = append(out, i)
	}
	return first, out, nil
}

// ack forgets everything up to a position that the core has.
func (p *spool) ack(position int64) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if position < p.acked || position > p.last {
		return fmt.Errorf("keeper: the core confirms position %d, and it was between %d and %d", position, p.acked, p.last)
	}
	if position == p.acked {
		return nil
	}
	p.waiting = p.waiting[position-p.acked:]
	p.acked = position
	// The newest file stays: an append can be writing to it.
	for len(p.segments) > 1 && p.segments[0].last <= position {
		old := p.segments[0]
		p.segments, p.size = p.segments[1:], p.size-old.size
		_ = old.file.Close()
		_ = os.Remove(old.path)
	}
	p.change()
	return nil
}

// state says what waits and since when, and gives a channel that closes with the next change.
func (p *spool) state() (acked, last int64, oldest time.Time, moved <-chan struct{}) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.waiting) > 0 {
		oldest = p.waiting[0].since
	}
	return p.acked, p.last, oldest, p.moved
}

// room says that the spool is not nearly full any more.
func (p *spool) room() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.size < p.max/4*3
}

func (p *spool) close() error {
	p.writing.Lock()
	defer p.writing.Unlock()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	p.closed = true
	var problems []error
	for _, s := range p.segments {
		problems = append(problems, s.file.Close())
	}
	return errors.Join(problems...)
}
