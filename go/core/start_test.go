package core

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/recordsqlite"
)

// lossyMarks is a place whose answers get lost: "k" is a good write, "l" one that was made and not answered, and
// "f" one that was not made. After the last letter all is well.
type lossyMarks struct {
	Marks
	orders string
}

func (m *lossyMarks) Save(ctx context.Context, old, next []byte) error {
	order := "k"
	if m.orders != "" {
		order, m.orders = m.orders[:1], m.orders[1:]
	}
	switch order {
	case "l":
		return errors.Join(errors.New("the answer was lost"), m.Marks.Save(ctx, old, next))
	case "f":
		return errors.New("no way to the place")
	}
	return m.Marks.Save(ctx, old, next)
}

// Starts that fail while the mark is written are no restore, in whatever order they fail.
func TestFailedStartsAreNoRestore(t *testing.T) {
	var orders []string
	for _, a := range "klf" {
		for _, b := range "klf" {
			for _, c := range "klf" {
				orders = append(orders, string([]rune{a, b, c}))
			}
		}
	}
	for _, first := range []bool{false, true} {
		for _, order := range orders {
			t.Run(fmt.Sprintf("%s first=%v", order, first), func(t *testing.T) {
				t.Parallel()
				p := newPlace(t)
				outside := p.options.Marks
				sender := ""
				if !first {
					c := p.open()
					p.keeper(c, runA, 1, spool1).send(start(), event("one"))
					sender = c.sender
					if err := c.Close(); err != nil {
						t.Fatal(err)
					}
				}
				for _, letter := range order {
					p.options.Marks = &lossyMarks{Marks: outside, orders: string(letter)}
					c, err := p.try(p.options)
					if (err == nil) != (letter == 'k') {
						t.Fatal(err)
					}
					if err != nil {
						continue
					}
					if sender == "" {
						sender = c.sender
					}
					if c.sender != sender {
						t.Fatal("a new sender")
					}
					if err := c.Close(); err != nil {
						t.Fatal(err)
					}
				}
				p.options.Marks = outside
				c := p.open()
				if sender != "" && c.sender != sender {
					t.Fatal("a new sender")
				}
				if !first {
					p.keeper(c, runA, 1, spool1).send(event("two"), end("completed"))
				}
			})
		}
	}
}

// Somebody without the keys writes a log of his own, while the core starts as a new sender. Its first mark is still
// the one of the old sender, so the mark says nothing about that log.
func TestALogUnderANewSenderIsNotTakenOnItsWord(t *testing.T) {
	for name, forge := range map[string]func(t *testing.T, w *record.Writer, store *recordsqlite.Store){
		"a run": func(t *testing.T, w *record.Writer, _ *recordsqlite.Store) {
			must(0, w.NewRun(t.Context(), runB))
			must(w.Observe(t.Context(), runB, event("never happened").Event))
		},
		"an entry": func(t *testing.T, w *record.Writer, _ *recordsqlite.Store) {
			must(0, w.NotePolicy(t.Context(), &record.Policy{ID: "forged", Version: "1", Source: "file", SHA384: strings.Repeat("a", 96)}))
		},
	} {
		t.Run(name, func(t *testing.T) {
			p := newPlace(t)
			c := p.open()
			p.keeper(c, runA, 1, spool1).send(start(), event("one"))
			if err := c.Close(); err != nil {
				t.Fatal(err)
			}
			backup := copyVolume(t, p.options.Dir)
			c = p.open() // the mark moves on
			first := c.sender
			if err := c.Close(); err != nil {
				t.Fatal(err)
			}
			p.options.Dir = backup
			outside := p.options.Marks
			p.options.Marks = &lossyMarks{Marks: outside, orders: "f"}
			if _, err := p.try(p.options); err == nil {
				t.Fatal("the start did not fail")
			}
			p.options.Marks = outside
			s := must(openState(filepath.Join(backup, fileState)))
			t.Cleanup(func() { _ = s.db.Close() })
			own, _, err := s.own()
			if err != nil || own.sender == first {
				t.Fatal("the core is no new sender", err)
			}
			must(0, s.db.Close())
			store := must(recordsqlite.Open(filepath.Join(backup, dirSenders, own.sender, fileLog)))
			t.Cleanup(func() { _ = store.Close() })
			w := must(record.NewWriter(t.Context(), record.WriterOptions{Store: store, DeviceID: own.sender, Clock: func() int64 { return p.now.Load() },
				Keys: func() ([]record.Signer, error) { return nil, errors.New("the forger has no keys") }}))
			forge(t, w, store)
			must(0, store.Close())

			c = p.open()
			if c.sender == own.sender {
				t.Error("the forged log was taken for the core's own, and will be sealed")
			}
			if previous, _ := linkOf(t, c); previous != first {
				t.Error("the new log names a log that nobody sealed:", previous)
			}
		})
	}
	// Without a forger the same start goes on under the sender that it began.
	p := newPlace(t)
	must(0, p.open().Close())
	backup := copyVolume(t, p.options.Dir)
	must(0, p.open().Close())
	p.options.Dir = backup
	outside := p.options.Marks
	p.options.Marks = &lossyMarks{Marks: outside, orders: "f"}
	_, err := p.try(p.options)
	if err == nil {
		t.Fatal("the start did not fail")
	}
	s := must(openState(filepath.Join(backup, fileState)))
	own, _, _ := s.own()
	must(0, s.db.Close())
	p.options.Marks = outside
	if c := p.open(); c.sender != own.sender {
		t.Error("a start that was broken off made one more sender")
	}
}

// Every write of the mark can lose its answer, also twice in a row. What stands outside is then one of the texts of
// this core, and no other core.
func TestMarksWithLostAnswersAreNoTakeover(t *testing.T) {
	for _, order := range []string{"lk", "llk", "lflk", "lfk", "fllfk", "flfflk"} {
		p := newPlace(t)
		c := p.open()
		outside := &lossyMarks{Marks: p.options.Marks, orders: order}
		c.marker.writing.Lock()
		c.marker.marks = outside
		c.marker.writing.Unlock()
		for i := range order {
			c.marker.move(map[string]Head{runA: {Seq: int64(i + 1)}}, nil)
			if err := c.marker.write(t.Context()); errors.Is(err, ErrMarkMoved) {
				t.Errorf("%s: write %d: the core stopped for a mark of its own", order, i+1)
			}
		}
		if err := c.marker.write(t.Context()); err != nil {
			t.Errorf("%s: %v", order, err)
		}
	}
}
