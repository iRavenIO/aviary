package live

import (
	"context"
	"errors"
	"io"
	"maps"

	"github.com/iRavenIO/aviary/go/files/exclude"
)

// Box is the side in the run.
type Box struct {
	// Dir is the project folder there.
	Dir string
	// Phase says what the run does while it is served.
	Phase string
}

// The phases of a run.
const (
	// PhaseFirst: the program waits for the first copy. The Mac ends it when both sides are the same.
	PhaseFirst = "first"
	// PhaseRun: the program runs. Only the run ends it, by the end of the stream.
	PhaseRun = "run"
	// PhaseLast: the program has ended, and the run waits for its last changes to be taken. The Mac ends it.
	PhaseLast = "last"
)

// Serve does what the Mac asks over c until the Mac ends the phase. An error is one of the stream.
func (b Box) Serve(ctx context.Context, c io.ReadWriteCloser) error {
	defer context.AfterFunc(ctx, func() { _ = c.Close() })()
	s := &serving{box: b, w: newWire(c)}
	defer func() {
		if s.tree != nil {
			_ = s.tree.Close()
		}
	}()
	for {
		var q question
		if err := s.w.hear(&q); err != nil {
			return err
		}
		if s.tree == nil {
			list, err := exclude.New(q.Exclude)
			if err == nil {
				s.tree, err = NewTree(b.Dir, list)
			}
			if err != nil {
				return errors.Join(s.w.say(answerOf(err)), s.w.w.Flush(), err)
			}
			_ = s.tree.Sweep(ctx)
		}
		if q.Do == doDone {
			return errors.Join(s.w.say(answer{}), s.w.w.Flush())
		}
		if err := s.do(ctx, q); err != nil {
			return err
		}
		// More questions wait already: their answers go together.
		if s.w.r.Buffered() == 0 {
			if err := s.w.w.Flush(); err != nil {
				return err
			}
		}
	}
}

type serving struct {
	box  Box
	w    *wire
	tree *Tree
	last map[string]Entry
	look *Look
}

func (s *serving) do(ctx context.Context, q question) error {
	entry := Entry{}
	if q.Entry != nil {
		entry = *q.Entry
	}
	switch q.Do {
	case doLook:
		return s.tell(ctx)
	case doGet:
		r, err := s.tree.Open(entry)
		return s.give(r, err)
	case doMember:
		if q.Member == nil {
			return s.w.say(answerOf(refuse(NotAllowed, "no file is named")))
		}
		r, err := s.tree.OpenMember(entry.Path, *q.Member)
		return s.give(r, err)
	case doPut:
		content := &pieces{w: s.w, room: MostFile}
		err := s.tree.Put(entry, q.Was, content)
		if entry.Kind == File {
			if lost := content.Close(); lost != nil {
				return lost
			}
		}
		return s.w.say(answerOf(err))
	case doDelete:
		if q.Was == nil {
			return s.w.say(answerOf(refuse(NotAllowed, "nothing is named")))
		}
		return s.w.say(answerOf(s.tree.Delete(*q.Was)))
	case doMembers:
		if s.look == nil || !same(at(s.look.Entries, entry.Path), &entry) {
			return s.w.say(answerOf(refuse(Changed, "%s is another one by now", entry.Path)))
		}
		return s.w.list(s.look.Members[entry.Path])
	case doGit:
		return s.git(ctx, q, entry)
	}
	return s.w.say(answerOf(refuse(NotAllowed, "the question is not known")))
}

// list sends the files of a folder `.git`.
func (w *wire) list(members []Member) error {
	for len(members) > listPart {
		if err := w.say(answer{More: true, Members: members[:listPart]}); err != nil {
			return err
		}
		members = members[listPart:]
	}
	return w.say(answer{Members: members})
}

func at(all map[string]Entry, p string) *Entry {
	if e, is := all[p]; is {
		return &e
	}
	return nil
}

func (s *serving) give(r io.ReadCloser, err error) error {
	if err != nil {
		return s.w.say(answerOf(err))
	}
	defer func() { _ = r.Close() }()
	if err := s.w.say(answer{}); err != nil {
		return err
	}
	return s.w.send(r)
}

// tell says what changed since the last time.
func (s *serving) tell(ctx context.Context) error {
	look, err := s.tree.Look(ctx)
	if err != nil {
		return s.w.say(answerOf(err))
	}
	part, size := answer{More: true}, 0
	next := func() error {
		if size++; size < listPart {
			return nil
		}
		err := s.w.say(part)
		part, size = answer{More: true}, 0
		return err
	}
	for p, e := range look.Entries {
		if old, is := s.last[p]; !is || !same(&old, &e) {
			part.Entries = append(part.Entries, e)
			if err := next(); err != nil {
				return err
			}
		}
	}
	for p := range s.last {
		if _, is := look.Entries[p]; !is {
			part.Gone = append(part.Gone, p)
			if err := next(); err != nil {
				return err
			}
		}
	}
	for p, why := range look.unclear {
		if part.Unclear == nil {
			part.Unclear = map[string]string{}
		}
		part.Unclear[p] = why
		if err := next(); err != nil {
			return err
		}
	}
	for _, p := range look.closed {
		part.Closed = append(part.Closed, p)
		if err := next(); err != nil {
			return err
		}
	}
	s.look, s.last = look, maps.Clone(look.Entries)
	part.More, part.Phase = false, s.box.Phase
	return s.w.say(part)
}

// git takes a folder `.git`: its list, then the files that are missing, each after it was asked for.
func (s *serving) git(ctx context.Context, q question, e Entry) error {
	members, err := s.w.members(q.Count)
	if err != nil {
		return err
	}
	for _, m := range members {
		if err := m.check(); err != nil {
			return errors.Join(s.w.list(nil), s.w.say(answerOf(err)))
		}
	}
	missing, err := s.tree.Missing(ctx, e.Path, members)
	if err != nil {
		return errors.Join(s.w.list(nil), s.w.say(answerOf(err)))
	}
	if err := errors.Join(s.w.list(missing), s.w.w.Flush()); err != nil {
		return err
	}
	next := 0
	var lost error
	err = s.tree.PutGit(ctx, e, q.Was, members, q.Config, func(m Member) (io.ReadCloser, error) {
		if next == len(missing) || missing[next].Path != m.Path {
			return nil, refuse(Changed, "%s is another one by now", e.Path)
		}
		next++
		return &heard{pieces{w: s.w, room: MostFile}, &lost}, nil
	})
	for ; lost == nil && next < len(missing); next++ {
		lost = (&pieces{w: s.w, room: MostFile}).Close()
	}
	if lost != nil {
		return lost
	}
	return s.w.say(answerOf(err))
}

// heard is a content whose stream may break.
type heard struct {
	pieces
	broke *error
}

func (h *heard) Close() error {
	*h.broke = h.pieces.Close()
	return *h.broke
}

// members reads a list with count files, which comes in parts.
func (w *wire) members(count int) ([]Member, error) {
	if count < 0 || count > mostEntries {
		return nil, errors.New("live: a list is too long")
	}
	var all []Member
	for {
		var a answer
		if err := w.hear(&a); err != nil {
			return nil, err
		}
		if err := a.err(); err != nil {
			return nil, err
		}
		if all = append(all, a.Members...); len(all) > mostEntries {
			return nil, errors.New("live: a list is too long")
		}
		if !a.More {
			break
		}
	}
	if count > 0 && len(all) != count {
		return nil, errors.New("live: a list is not whole")
	}
	return all, nil
}
