package record

import (
	"context"
	"errors"
	"iter"
	"maps"
	"slices"
	"sync"
)

// memStore is a store in memory. A transaction works on a copy, so an error leaves nothing behind.
type memStore struct {
	mu    sync.Mutex
	state memState
	// step is called before each change and can fail it. Nil: nothing fails.
	step func() error
}

type memState struct {
	sender  string
	runs    map[string]RunRow
	records map[string][]StoredRecord
	install []InstallEntry
	seals   map[string][][]byte
}

func newMemStore() *memStore {
	return &memStore{state: memState{runs: map[string]RunRow{}, records: map[string][]StoredRecord{}, seals: map[string][][]byte{}}}
}

type memTx struct {
	*memState
	step func() error
}

func (s memState) clone() memState {
	s.runs, s.records, s.seals = maps.Clone(s.runs), maps.Clone(s.records), maps.Clone(s.seals)
	return s
}

func (m *memStore) Update(_ context.Context, f func(Tx) error) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	state := m.state.clone()
	step := m.step
	if step == nil {
		step = func() error { return nil }
	}
	if err := f(memTx{&state, step}); err != nil {
		return err
	}
	// The commit is a step as well.
	if err := step(); err != nil {
		return err
	}
	m.state = state
	return nil
}

func (m *memStore) View(_ context.Context, f func(Reader) error) error {
	m.mu.Lock()
	state := m.state.clone()
	m.mu.Unlock()
	return f(memTx{&state, nil})
}

func (t memTx) Sender() (string, error) { return t.sender, nil }

func (t memTx) Run(id string) (RunRow, bool, error) {
	row, ok := t.runs[id]
	return row, ok, nil
}

func each[T any](values []T) iter.Seq2[T, error] {
	return func(yield func(T, error) bool) {
		for _, value := range values {
			if !yield(value, nil) {
				return
			}
		}
	}
}

func (t memTx) Runs() iter.Seq2[RunRow, error] {
	return each(slices.SortedFunc(maps.Values(t.runs), func(a, b RunRow) int {
		if a.ID < b.ID {
			return -1
		}
		return 1
	}))
}

func (t memTx) Head(run string) (int64, Hash, error) {
	list := t.records[run]
	if len(list) == 0 {
		return 0, Hash{}, nil
	}
	last := list[len(list)-1]
	hash, ok := ParseHash(last.Hash)
	if !ok {
		return 0, Hash{}, errors.New("no hash")
	}
	return last.Seq, hash, nil
}

func (t memTx) Records(run string, from int64) iter.Seq2[StoredRecord, error] {
	list := t.records[run]
	at, _ := slices.BinarySearchFunc(list, from, func(r StoredRecord, seq int64) int { return int(r.Seq - seq) })
	return each(list[at:])
}

func (t memTx) LastEntry() (InstallEntry, bool, error) {
	if len(t.install) == 0 {
		return InstallEntry{}, false, nil
	}
	return t.install[len(t.install)-1], true, nil
}

func (t memTx) Entries(q EntryQuery) iter.Seq2[InstallEntry, error] {
	return each(slices.DeleteFunc(slices.Clone(t.install), func(e InstallEntry) bool {
		return e.ID < q.From || (q.Kind != "" && e.Kind != q.Kind) || (q.Run != "" && (e.RunID == nil || *e.RunID != q.Run))
	}))
}

func (t memTx) Seals(run string, newestFirst bool) iter.Seq2[[]byte, error] {
	list := slices.Clone(t.seals[run])
	if newestFirst {
		slices.Reverse(list)
	}
	return each(list)
}

func (t memTx) SealsBetween(run string, after, last int64) iter.Seq2[[]byte, error] {
	return each(slices.DeleteFunc(slices.Clone(t.seals[run]), func(signed []byte) bool {
		_, seq := claimOf(signed)
		return seq == nil || *seq <= after || *seq > last
	}))
}

func (t memTx) SetSender(device string) error {
	t.sender = device
	return t.step()
}

func (t memTx) PutRun(row RunRow) error {
	t.runs[row.ID] = row
	return t.step()
}

func (t memTx) AddRecord(run string, seq int64, record []byte, hash Hash) error {
	if have, _, _ := t.Head(run); seq != have+1 {
		return errors.New("the seq does not follow")
	}
	t.records[run] = append(slices.Clip(t.records[run]), StoredRecord{seq, Stored{Bytes: slices.Clone(record), Hash: hash.String()}})
	return t.step()
}

func (t memTx) AddEntry(e InstallEntry) error {
	if e.ID != int64(len(t.install))+1 {
		return errors.New("the id does not follow")
	}
	t.install = append(slices.Clip(t.install), e)
	return t.step()
}

func (t memTx) AddSeal(run string, signed []byte) error {
	t.seals[run] = append(slices.Clip(t.seals[run]), slices.Clone(signed))
	return t.step()
}

func (t memTx) DeleteRun(run string) error {
	delete(t.runs, run)
	delete(t.records, run)
	return t.step()
}
