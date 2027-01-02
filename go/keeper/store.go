package keeper

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// writeCeiling is how long a write of a record may take before the log counts as lost.
const writeCeiling = 250 * time.Millisecond

// sendCeiling is how old the oldest record may be that the core does not have.
const sendCeiling = 60 * time.Second

// store is run.Store on the keeper's own volume. A record is safe when the spool has it; the sender gives it to
// the core from there. As long as the log is in danger the store says so at once, first to the valve and then
// to the driver.
//
//	spool/          the records that the core does not have yet
//	stdout, stderr  the output of the program, up to a limit
//	result.json     the result
type store struct {
	dir    string
	spool  *spool
	sender *sender
	// logLost is told at once when the log is in danger, and when it is not any more. Set before the first record.
	logLost func(bool)

	writing sync.Mutex      // one record at a time. Nothing that only asks waits for the disk
	once    map[string]bool // the records with an ID that are written
	beat    int64           // the position of the newest heartbeat
	closed  bool

	mu sync.Mutex // never held while something waits for the disk
	// What fault needs. It must answer while a write hangs.
	started, ended bool
	pending        int         // writes that have not come back
	lost           int64       // what happened and stands in no record of its own
	missed         record.Loss // the part of it that no record of a loss names yet
	owed           []owed      // what must stand in the log before anything that comes later

	health chan run.CutReason
	said   run.CutReason
	broken bool   // the last write failed
	slow   int    // writes that wait longer than the ceiling
	late   bool   // the last write that ended took too long
	full   bool   // the spool has no room
	behind bool   // the core does not take the records
	cut    string // what the core said
	short  bool   // the output of the program could not be written
	inputs map[run.InputName][]byte
	drops  map[string]uint64
	modes  struct { // of the agent, as its hook said
		now  string // also when it is not recorded any more
		last string
		told int
	}
}

type owed struct {
	id string
	v  saved
}

// closeWait is how long the end waits for a write that hangs.
const closeWait = 2 * time.Second

var errOver = errors.New("keeper: the log of the run has its end")

func newStore(dir string, max int64) (*store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	// A keeper that starts twice has lost its state, and must not go on as if it had not.
	p, err := newSpool(filepath.Join(dir, "spool"), max)
	if err != nil {
		return nil, err
	}
	return &store{
		dir: dir, spool: p, logLost: func(bool) {}, once: map[string]bool{}, health: make(chan run.CutReason, 1),
		inputs: map[run.InputName][]byte{}, drops: map[string]uint64{},
	}, nil
}

// errQuota says that the output of the program is over its limit.
var errQuota = errors.New("keeper: the output has reached its limit")

// write returns when the record is on the disk. The time for it runs from here on, also while it waits for the
// write before it: a disk that hangs is told while it hangs. own is for what the keeper itself says of the run.
func (s *store) write(id string, v saved, own bool) error {
	begun, slow := time.Now(), false
	waiting := time.AfterFunc(writeCeiling, func() { s.set(func() { s.slow, slow = s.slow+1, true }) })
	s.set(func() {
		s.pending++
		s.started = s.started || id == "start"
	})
	wrote, err := s.put(id, v, own)
	waiting.Stop()
	s.set(func() {
		s.pending--
		s.ended = s.ended || id == "end" && err == nil
		if slow {
			s.slow--
		}
		slow = true // the timer can still come: it must not count
		switch {
		case err == nil:
			if wrote { // one that was there already, or that is not needed, says nothing of the disk
				s.broken, s.late = false, time.Since(begun) > writeCeiling
			}
		case errors.Is(err, errFull):
			s.full = true
		case isOfItself(err):
		default:
			s.broken = true
		}
	})
	return err
}

// isOfItself says that a record cannot be written because of what is in it. The log has no fault then.
func isOfItself(err error) bool { return errors.Is(err, errLarge) || errors.Is(err, record.ErrRefused) }

// put says whether it wrote something.
func (s *store) put(id string, v saved, own bool) (bool, error) {
	s.writing.Lock()
	defer s.writing.Unlock()
	if err := s.settleLocked(); err != nil {
		return false, err
	}
	if id != "" && s.once[id] {
		return false, nil // the first try got through
	}
	if s.once["end"] {
		return false, errOver
	}
	if acked, _, _, _ := s.spool.state(); v.Type == intake.ItemHeartbeat && s.beat > acked {
		return false, nil // the core does not have the last one, and a new one would tell it nothing
	}
	at, err := s.spool.append(v, own)
	if err != nil {
		return false, err
	}
	if v.Type == intake.ItemHeartbeat {
		s.beat = at
	}
	if id != "" {
		s.once[id] = true
	}
	return true, nil
}

// closedID begins the ID of the closing of an exec.
const closedID = "closed "

// owe writes a record that the log must not lack. When that fails it is tried again before each later record, so
// the end marker cannot stand without it. Before the start there is no log to put it into.
func (s *store) owe(id string, v saved) {
	s.mu.Lock()
	started := s.started
	if started {
		s.owed = append(s.owed, owed{id, v})
	}
	s.mu.Unlock()
	if !started {
		return
	}
	s.set(func() { s.pending++ })
	err := s.settle()
	s.set(func() {
		s.pending--
		s.broken = s.broken || err != nil
	})
}

// settle writes what is owed.
func (s *store) settle() error {
	s.writing.Lock()
	defer s.writing.Unlock()
	return s.settleLocked()
}

func (s *store) settleLocked() error {
	if s.closed {
		return os.ErrClosed
	}
	if s.once["end"] {
		s.mu.Lock()
		for _, o := range s.owed {
			if strings.HasPrefix(o.id, closedID) {
				s.lost++ // an exec whose end the log does not have. A wall that falls after the end is no fall
			}
		}
		s.owed = nil // nothing stands after the end marker
		s.mu.Unlock()
		return nil
	}
	for s.once["start"] {
		s.mu.Lock()
		all := s.owed
		s.mu.Unlock()
		if len(all) == 0 {
			break
		}
		if o := all[0]; !s.once[o.id] {
			if _, err := s.spool.append(o.v, true); err != nil {
				return err
			}
			s.once[o.id] = true
		}
		s.mu.Lock()
		s.owed = s.owed[1:]
		s.mu.Unlock()
	}
	return nil
}

// set changes what is known of the log, and says what follows from it: first to the valve, then to the driver.
func (s *store) set(change func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	change()
	var r run.CutReason
	switch {
	case s.cut == intake.CutQuota:
		r = run.CutBodyQuota
	case s.broken, s.late, s.slow > 0, s.full, s.behind, s.short, s.cut != "":
		r = run.CutLogUnavailable
	}
	if r == s.said {
		return
	}
	s.said = r
	s.logLost(r != "")
	// An older word that nobody read yet is replaced.
	select {
	case <-s.health:
	default:
	}
	s.health <- r
}

// nodeOpened records that the machine's own node answers since the start. Before the start marker the driver does it.
func (s *store) nodeOpened(w run.NodeWall) {
	r := w.Record()
	r.Time = time.Now()
	if v, err := savedOf(r); err == nil {
		s.owe(r.ID, v)
	}
}

// fallen records that a wall fell, if the run has begun in the log. The end marker comes after it.
func (s *store) fallen(f Fall) {
	attrs := map[string]any{"alert": "wall", "detail": f.Why}
	putSome(attrs, "listener", f.Listener)
	putSome(attrs, "visitor", f.Visitor)
	v, err := event(fromKeeper, trustHost, "alert", outcomeError, "The network rule of the cluster does not hold", time.Now(), attrs)
	if err == nil {
		s.owe("wall", v)
	}
}

// fault says what is missing of the log of a run that is over. It waits for nothing.
func (s *store) fault() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch {
	case s.pending > 0:
		return errors.New("keeper: a write of the log hangs")
	case len(s.owed) > 0:
		return fmt.Errorf("keeper: the log lacks the record %q", s.owed[0].id)
	case s.started && !s.ended:
		return errors.New("keeper: the log has no end of the run")
	case s.lost > 0:
		return fmt.Errorf("keeper: %d records of the run were lost", s.lost)
	}
	return s.sender.fault(s.started)
}

// outputLost is told once for each stream of the program that cannot be kept whole. One that is over its limit marks
// the result as cut and nothing more: only a write that fails says something about the log.
func (s *store) outputLost(err error) {
	if !errors.Is(err, errQuota) {
		s.set(func() { s.short = true })
	}
}

// Health implements run.Store.
func (s *store) Health() <-chan run.CutReason { return s.health }

// Record implements run.Store.
func (s *store) Record(ctx context.Context, r run.Record) error {
	if r.Time.IsZero() {
		r.Time = time.Now()
	}
	v, err := savedOf(r)
	if err != nil {
		return err
	}
	if v.Type == intake.ItemStart {
		// A run that the core cannot take, or that is over there, must not start.
		w, err := s.sender.welcome(ctx)
		if err != nil {
			return err
		}
		if w.State != intake.RunNew {
			return fmt.Errorf("%w: the run is %s there already", ErrCore, w.State)
		}
	}
	if v.Type == intake.ItemEnd {
		s.tellLoss()
	}
	return s.write(r.ID, v, true)
}

// observe writes something that has happened. When that fails, the loss is counted, and a record of it
// follows as soon as one can be written.
func (s *store) observe(v saved, err error) {
	alone := err != nil // the fault is of this record, and not of the log
	if err == nil {
		err = s.write("", v, false)
		alone = isOfItself(err)
	}
	if errors.Is(err, errOver) {
		return // a helper counts until it is gone, and the log had its end before that
	}
	if err != nil {
		s.mu.Lock()
		s.lost++
		if s.missed.Count == 0 {
			s.missed = record.Loss{What: "event", FromTs: micros(time.Now()), Reason: "the keeper could not write it"}
		}
		s.missed.Count++
		s.mu.Unlock()
		if !alone {
			return
		}
	}
	s.tellLoss()
}

// tellLoss writes the loss that is counted, if there is one.
func (s *store) tellLoss() {
	s.mu.Lock()
	lost := s.missed
	s.missed = record.Loss{}
	s.mu.Unlock()
	if lost.Count == 0 {
		return
	}
	lost.ToTs = micros(time.Now())
	if s.write("", saved{Type: intake.ItemLoss, Loss: &lost}, true) == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	lost.Count += s.missed.Count
	s.missed = lost
}

// modeNow is the mode that the agent told last, empty as long as it told none.
func (s *store) modeNow() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.modes.now
}

// helper writes what a helper reports.
func (s *store) helper(name string, m pod.Message) {
	if d, ok := m.(pod.DropCounters); ok {
		s.counters(name, d)
		return
	}
	if v, ok, err := helperEvent(name, m); ok || err != nil {
		s.observe(v, err)
	}
}

// counters writes what av-netstack threw away since it told the last time.
func (s *store) counters(name string, d pod.DropCounters) {
	fresh, total := map[string]uint64{}, uint64(0)
	s.mu.Lock()
	for _, c := range d.Counters {
		key := name + " " + c.Kind
		if c.Packets > s.drops[key] {
			n := c.Packets - s.drops[key]
			fresh[c.Kind], s.drops[key] = n, c.Packets
			total += n
		}
	}
	s.mu.Unlock()
	if total == 0 {
		return
	}
	s.observe(event(fromGateway, trustHost, "blocked", outcomeBlocked, fmt.Sprintf("Packets dropped: %d", total), time.Now(),
		map[string]any{"helper": "av-" + name, "packets": total, "dropped": fresh}))
}

// past writes how many packets tried to leave the machine past the tunnel. Only the guest program says so.
func (s *store) past(packets uint64) {
	s.observe(event(fromGuest, trustGuest, "blocked", outcomeBlocked,
		fmt.Sprintf("Packets past the tunnel, stopped in the machine: %d", packets), time.Now(), map[string]any{"packets": packets}))
}

// watch finds a core that does not take the records. It ends with ctx.
func (s *store) watch(ctx context.Context) {
	t := time.NewTicker(time.Second)
	defer t.Stop()
	for {
		s.look()
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func (s *store) look() {
	_, _, oldest, _ := s.spool.state()
	behind, room := !oldest.IsZero() && time.Since(oldest) > sendCeiling, s.spool.room()
	s.set(func() {
		s.behind = behind
		s.full = s.full && !room
	})
}

// archive is where an upload of files is kept until the machine has it.
func (s *store) archive() string { return filepath.Join(s.dir, "files.in") }

// WriteInput implements run.Store. The environment stays in memory. The archive is on the disk; the driver holds it to
// the size that the request named.
func (s *store) WriteInput(_ context.Context, name run.InputName, at int64, b []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if name == run.InputFiles {
		return writeAt(s.archive(), at, b)
	}
	have := s.inputs[name]
	if at < 0 || at > int64(len(have)) {
		return errors.New("keeper: a gap in an input")
	}
	if at+int64(len(b)) > run.MaxEnvironmentBytes {
		return errors.New("keeper: an input is too large")
	}
	s.inputs[name] = append(have[:at:at], b...)
	return nil
}

// ReadInput implements run.Store.
func (s *store) ReadInput(_ context.Context, name run.InputName) (io.ReadCloser, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if name == run.InputFiles {
		return os.Open(s.archive())
	}
	b, ok := s.inputs[name]
	if !ok {
		return nil, os.ErrNotExist
	}
	return io.NopCloser(bytes.NewReader(b)), nil
}

// DropInputs implements run.Store.
func (s *store) DropInputs(context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	clear(s.inputs)
	if err := os.Remove(s.archive()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}

// writeAt puts b at the position at of a file, which is no longer after it. At 0 the file begins anew.
func writeAt(path string, at int64, b []byte) error {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	switch at0, err := f.Stat(); {
	case err != nil:
		return err
	case at < 0 || at > at0.Size():
		return errors.New("keeper: a gap in an input")
	}
	if err := f.Truncate(at); err != nil {
		return err
	}
	if _, err := f.WriteAt(b, at); err != nil {
		return err
	}
	return f.Close()
}

// SavePart implements run.Store.
func (s *store) SavePart(_ context.Context, p run.PartName, r io.Reader) error {
	path := filepath.Join(s.dir, "part-"+string(p))
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, r)
	if err := errors.Join(err, f.Close()); err != nil {
		_ = os.Remove(path)
		return err
	}
	return s.sender.upload("result", string(p), path)
}

// ResultFile is the name that the result itself has at the core. Its parts have their own names.
const ResultFile = "result.json"

// SaveResult implements run.Store.
func (s *store) SaveResult(_ context.Context, r run.Result) error {
	path := filepath.Join(s.dir, ResultFile)
	if err := writeJSON(path, r); err != nil {
		return err
	}
	return s.sender.upload("result", ResultFile, path)
}

// output opens a file for one stream of the program, which takes at most limit bytes and then gives errQuota.
func (s *store) output(name string, limit int64) (io.WriteCloser, io.Writer, error) {
	f, err := os.OpenFile(filepath.Join(s.dir, name), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, nil, err
	}
	return f, &capped{w: f, left: limit}, nil
}

// close waits a while for the last write, and then leaves the file to the end of the process.
func (s *store) close() error {
	done := make(chan error, 1)
	go func() {
		s.writing.Lock()
		defer s.writing.Unlock()
		s.closed = true
		done <- s.spool.close()
	}()
	select {
	case err := <-done:
		return err
	case <-time.After(closeWait):
		return errors.New("keeper: a write of the log hangs")
	}
}

// writeJSON puts v into a file that is there whole or not at all.
func writeJSON(path string, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".new-*")
	if err != nil {
		return err
	}
	_, err = f.Write(append(b, '\n'))
	err = errors.Join(err, f.Sync(), f.Close())
	if err == nil {
		err = os.Rename(f.Name(), path)
	}
	if err != nil {
		_ = os.Remove(f.Name())
	}
	return err
}
