package core

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// Head is the newest sealed head of one chain.
type Head struct {
	Seq  int64
	Hash record.Hash
}

// Mark is what the core keeps outside its volume (section 8.1 of the contract): who it is, which start of it
// was the last one, and the newest sealed heads. With it the core sees that its volume was put back to an
// older state or that somebody rewrote it.
type Mark struct {
	Sender string
	// Boot is a text by chance, new at each start of the core. The volume has it too.
	Boot    string
	Install Head
	// Runs has the runs that are not ended. An ended run is covered by Install.
	Runs map[string]Head
}

// Marks keeps the one mark of a core outside its volume: in a Secret of its own on a cluster.
type Marks interface {
	// Load gives the mark, or nil when there is none. An error is never "there is none".
	Load(ctx context.Context) ([]byte, error)
	// Save puts next in the place of old and is durable when it returns. When something else than old is
	// there it changes nothing and gives [ErrMarkMoved]. old is nil when there was none.
	Save(ctx context.Context, old, next []byte) error
}

// ErrMarkMoved: another core has written the mark since.
var ErrMarkMoved = errors.New("core: the mark is not the one that this core wrote")

// maxMarks is the most live runs that have a mark. A run above it is not sealed, and its log says so.
const maxMarks = 512

const maxMarkText = 256 << 10

func (h Head) value() record.Value {
	return record.ObjectValue(record.Field("seq", record.WholeValue(h.Seq)), record.Field("head", record.TextValue(h.Hash.String())))
}

func headOf(value record.Value) (Head, bool) {
	seq, hasSeq := value.Get("seq").Whole()
	text, _ := value.Get("head").Text()
	hash, hasHash := record.ParseHash(text)
	return Head{Seq: seq, Hash: hash}, hasSeq && hasHash
}

// bytes gives the text with a MAC. Whoever may write the mark but does not have the key of the store can put an older
// one back, and cannot make one.
func (m Mark) bytes(key []byte) ([]byte, error) {
	runs := make([]record.Member, 0, len(m.Runs))
	for run, head := range m.Runs {
		runs = append(runs, record.Field(run, head.value()))
	}
	members := []record.Member{record.Field("schema", record.TextValue("aviary-core-mark/v1")),
		record.Field("device_id", record.TextValue(m.Sender)), record.Field("boot", record.TextValue(m.Boot)),
		record.Field("install", m.Install.value()), record.Field("runs", record.ObjectValue(runs...))}
	mac, err := macOf(members, key)
	if err != nil {
		return nil, err
	}
	return record.ObjectValue(append(members, record.Field("mac", record.TextValue(mac)))...).Canonical()
}

// macOf gives the MAC over the canonical text of a mark without the member that has it.
func macOf(members []record.Member, key []byte) (string, error) {
	text, err := record.ObjectValue(members...).Canonical()
	if err != nil {
		return "", err
	}
	mac := hmac.New(sha512.New384, key)
	_, _ = mac.Write(text)
	return "hmac-sha384:" + hex.EncodeToString(mac.Sum(nil)), nil
}

func markOf(text, key []byte) (*Mark, error) {
	bad := errors.New("core: the mark cannot be read")
	value, err := record.Parse(text, maxMarkText)
	if err != nil {
		return nil, bad
	}
	given, _ := value.Get("mac").Text()
	mac, err := macOf(slices.DeleteFunc(slices.Clone(value.Members()), func(m record.Member) bool { return m.Name == "mac" }), key)
	if err != nil {
		return nil, bad
	}
	if !hmac.Equal([]byte(given), []byte(mac)) {
		return nil, errors.New("core: the mark was not written by a core with this key of the store: somebody changed it, or the key is another one")
	}
	m := Mark{Runs: map[string]Head{}}
	schema, _ := value.Get("schema").Text()
	sender, hasSender := value.Get("device_id").Text()
	boot, hasBoot := value.Get("boot").Text()
	install, hasInstall := headOf(value.Get("install"))
	if schema != "aviary-core-mark/v1" || !hasSender || !hasBoot || !hasInstall || boot == "" {
		return nil, bad
	}
	m.Sender, m.Boot, m.Install = sender, boot, install
	for _, member := range value.Get("runs").Members() {
		head, ok := headOf(member.Value)
		if !ok {
			return nil, bad
		}
		m.Runs[member.Name] = head
	}
	return &m, nil
}

// FileMarks keeps the mark in a file, for tests and for a core that has a second disk. The file must not be on the
// volume of the core.
type FileMarks string

// Load is part of [Marks].
func (f FileMarks) Load(context.Context) ([]byte, error) {
	text, err := os.ReadFile(string(f))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	return text, err
}

var fileMarks sync.Mutex

// Save is part of [Marks].
func (f FileMarks) Save(ctx context.Context, old, next []byte) error {
	fileMarks.Lock()
	defer fileMarks.Unlock()
	held, err := lock(string(f) + ".lock")
	if err != nil {
		return err
	}
	defer func() { _ = held.Close() }()
	now, err := f.Load(ctx)
	if err != nil {
		return err
	}
	if (now == nil) != (old == nil) || !bytes.Equal(now, old) {
		return ErrMarkMoved
	}
	beside := string(f) + ".new"
	if err := os.Remove(beside); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := writeNew(beside, next); err != nil {
		return err
	}
	if err := os.Rename(beside, string(f)); err != nil {
		return err
	}
	return syncFolder(filepath.Dir(string(f)))
}

// marker keeps the newest heads in memory, and one goroutine writes them out after the log has them. So a mark is never ahead of the log.
type marker struct {
	marks Marks
	key   []byte

	mu   sync.Mutex
	mark Mark
	// stored is what is outside. tried are the texts that a Save without an answer may have left there since.
	stored  []byte
	tried   map[record.Hash]bool
	trouble error

	writing sync.Mutex
	changed chan struct{}
}

func (m *marker) head(run string) (Head, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if run == "" {
		return m.mark.Install, m.mark.Install.Seq > 0
	}
	head, ok := m.mark.Runs[run]
	return head, ok
}

// room is true when the run can get a mark.
func (m *marker) room(run string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	_, has := m.mark.Runs[run]
	return has || len(m.mark.Runs) < maxMarks
}

// move takes the heads of a transaction that is durable.
func (m *marker) move(heads map[string]Head, gone []string) {
	if len(heads) == 0 && len(gone) == 0 {
		return
	}
	m.mu.Lock()
	for run, head := range heads {
		if run == "" {
			m.mark.Install = head
		} else {
			m.mark.Runs[run] = head
		}
	}
	for _, run := range gone {
		delete(m.mark.Runs, run)
	}
	m.mu.Unlock()
	select {
	case m.changed <- struct{}{}:
	default:
	}
}

// write puts the marks outside. It is safe to call it at any time.
func (m *marker) write(ctx context.Context) error {
	m.writing.Lock()
	defer m.writing.Unlock()
	m.mu.Lock()
	next, err := m.mark.bytes(m.key)
	stored, tried := m.stored, len(m.tried) > 0
	m.mu.Unlock()
	if err != nil {
		return err
	}
	if tried || bytes.Equal(next, stored) {
		// An answer got lost, so what stands there may be any text that was tried since. Or nothing is new here;
		// something can be new there: another core that took over.
		now, err := m.marks.Load(ctx)
		if err != nil {
			return m.after(stored, nil, err)
		}
		if !m.ours(now, stored) {
			return m.after(stored, nil, ErrMarkMoved)
		}
		stored = now
	}
	if bytes.Equal(next, stored) {
		return m.after(next, nil, nil)
	}
	switch err := m.marks.Save(ctx, stored, next); {
	case err == nil:
		return m.after(next, nil, nil)
	case errors.Is(err, ErrMarkMoved):
		return m.after(stored, nil, err)
	default:
		return m.after(stored, next, err)
	}
}

func (m *marker) ours(now, stored []byte) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return (now == nil) == (stored == nil) && bytes.Equal(now, stored) || now != nil && m.tried[record.HashOf(now)]
}

// after keeps what a write came to. tried is a text of which nobody knows whether it stands outside.
func (m *marker) after(stored, tried []byte, err error) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.trouble, m.stored = err, stored
	switch {
	case err == nil:
		m.tried = nil
	case tried != nil:
		if m.tried == nil {
			m.tried = map[record.Hash]bool{}
		}
		m.tried[record.HashOf(tried)] = true
	}
	return err
}

// markRetry is how long the core waits before it tries again to write a mark, and how often it looks whether another
// core has taken over.
const markRetry = time.Minute

func (m *marker) loop(ctx context.Context, stop func(error), log func(string, error)) {
	timer := time.NewTimer(markRetry)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-m.changed:
		case <-timer.C:
		}
		err := m.write(ctx)
		switch {
		case errors.Is(err, ErrMarkMoved):
			stop(ErrTakenOver)
			return
		case err != nil && ctx.Err() == nil:
			log("the mark outside the volume was not written", err)
		}
		timer.Reset(markRetry)
	}
}
