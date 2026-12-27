package client

import (
	"errors"
	"fmt"

	"github.com/iRavenIO/aviary/go/record"
)

// Watch checks the records of a run while they come, with the keys of the core that were pinned. A record names the hash
// of the one before it, and a seal signs the hash of one record, so a good seal proves every record up to it. It does not
// judge what the records say, or whether the log has its end: Verify does that.
type Watch struct {
	core     *Core
	run      string
	device   string
	last     int64
	head     string // the hash of the last record, or empty when nobody knows it
	verified int64
	open     []record.Hash // of the records that no seal has proved, the last one last
}

// mostOpen is how many records without a seal are remembered. An older one is only proved by a later seal.
const mostOpen = 100_000

// ErrLog is an answer of a place that is no true log. It does not get better with another try.
var ErrLog = errors.New("the log of the place is not good")

// Watch begins after the record of that number. head is the hash of that record, which the caller has from before. When it
// is empty nobody holds the first record against it.
func (c *Client) Watch(run string, after int64, head string) (*Watch, error) {
	if c.core == nil {
		return nil, errors.New("the place has no fingerprint, so nobody can tell whose log this is")
	}
	if _, ok := record.ParseHash(head); head != "" && (!ok || after == 0) || after < 0 {
		return nil, errors.New("this is not the hash of a record")
	}
	return &Watch{core: c.core, run: run, last: after, head: head, verified: after}, nil
}

// Verified is the number up to which a seal proves the records that were added.
func (w *Watch) Verified() int64 { return w.verified }

// Again is the number after which a caller asks once more when its connection broke, so that no seal is missed.
func (w *Watch) Again() int64 { return w.last - int64(len(w.open)) }

// Same holds a record that came once more against the one that was added.
func (w *Watch) Same(seq int64, data []byte) error {
	if i := seq - w.Again() - 1; i < 0 || i >= int64(len(w.open)) || w.open[i] != record.HashOf(data) {
		return fmt.Errorf("%w: record %d is another one than before", ErrLog, seq)
	}
	return nil
}

// Record adds the next record.
func (w *Watch) Record(data []byte) error {
	bad := func(what string) error { return fmt.Errorf("%w: record %d %s", ErrLog, w.last+1, what) }
	r, err := record.Read(data)
	if err != nil {
		return bad("cannot be read")
	}
	seq, _ := r.Get("seq").Whole()
	run, _ := r.Get("run_id").Text()
	device, _ := r.Get("device_id").Text()
	link, linked := r.Get("prev_hash").Text()
	switch {
	case seq != w.last+1:
		return bad("has another number")
	case run != w.run:
		return bad("is of another run")
	case device == "" || w.device != "" && device != w.device:
		return bad("is of another sender")
	case linked != (seq > 1), w.head != "" && link != w.head:
		return bad("does not follow the one before it")
	}
	hash := record.HashOf(data)
	w.last, w.head, w.device = seq, hash.String(), device
	if w.open = append(w.open, hash); len(w.open) > mostOpen {
		w.open = w.open[1:]
	}
	return nil
}

// Seal checks a seal of the run.
func (w *Watch) Seal(data []byte) error {
	s, err := record.OpenSeal(data, record.PolicyHybrid, w.core.keys)
	if err != nil {
		return fmt.Errorf("%w: a seal is not one of the pinned core", ErrLog)
	}
	first := w.last - int64(len(w.open)) + 1
	switch {
	case s.Scope != record.ScopeRun || s.RunID != w.run || w.device != "" && s.DeviceID != w.device || s.Seq > w.last:
		return fmt.Errorf("%w: a seal is about something else", ErrLog)
	case s.Seq < first:
		return nil // it was sent before, or is about records that this caller did not see
	case w.open[s.Seq-first] != s.Head:
		return fmt.Errorf("%w: record %d is not the one that was sealed", ErrLog, s.Seq)
	}
	w.open, w.verified = w.open[s.Seq-first+1:], s.Seq
	return nil
}
