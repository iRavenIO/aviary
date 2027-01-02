package live

import (
	"context"
	"errors"
	"io"
	"time"
)

// toMac takes what changed in the run.
func (s *Sync) toMac(ctx context.Context, w *wire, steps []step, r *result) error {
	steps = order(steps)
	err := both(w, func() error {
		for _, t := range steps {
			if t.put != nil && t.put.Kind == File {
				if err := w.say(question{Do: doGet, Entry: t.put}); err != nil {
					return err
				}
			}
		}
		return nil
	}, func() error {
		lost := map[string]bool{} // folders that did not come
		for _, t := range steps {
			if err := ctx.Err(); err != nil {
				return err
			}
			if t.put != nil && t.put.Kind == Git {
				continue
			}
			err, broke := s.takeOne(ctx, w, t, s.under(t.path, lost))
			if broke != nil {
				return broke
			}
			if err != nil && t.put != nil {
				lost[t.path] = true
			}
			s.tookOne(t, err, r)
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, t := range steps {
		if t.put == nil || t.put.Kind != Git {
			continue
		}
		err, broke := s.takeGit(ctx, w, s.mac, *t.put, t.was, func() error { return s.remember(ctx, t) })
		if broke != nil {
			return broke
		}
		s.tookOne(t, err, r)
	}
	return nil
}

// takeOne does one step on the Mac. broke is an error of the stream. skip: only what comes is read.
func (s *Sync) takeOne(ctx context.Context, w *wire, t step, skip bool) (err, broke error) { //nolint:revive,staticcheck // the first one is of the file
	var content *pieces
	if t.put != nil && t.put.Kind == File {
		var a answer
		if err := w.hear(&a); err != nil {
			return nil, err
		}
		if err := a.err(); err != nil {
			return refuse(Changed, "%s is another one by now", t.path), nil
		}
		content = &pieces{w: w, room: t.put.Size}
		defer func() { broke = errors.Join(broke, content.Close()) }()
	}
	if skip {
		return refuse(Changed, "the folder of %s did not come", t.path), nil
	}
	if err := s.remember(ctx, t); err != nil {
		return err, nil
	}
	if t.put == nil {
		return s.mac.Delete(*t.was), nil
	}
	s.took += t.put.Size
	return s.mac.Put(*t.put, t.was, content), nil
}

// remember keeps what the person had at a place, before the run changes it there.
func (s *Sync) remember(ctx context.Context, t step) error {
	if last, is := s.taken.all[t.path]; is && same(last, t.was) {
		return nil // this is of the run itself, and what was there before is kept already
	}
	folder, name, err := s.before.parent(t.path, t.was != nil)
	if err != nil {
		if t.was == nil {
			return nil // nothing is kept there
		}
		return err
	}
	err = folder.RemoveAll(name)
	_ = folder.Close()
	if err != nil || t.was == nil {
		return err
	}
	return copyOne(ctx, s.mac, s.before, *t.was, nil)
}

// copyOne copies a thing from one tree to another.
func copyOne(ctx context.Context, from, to *Tree, e Entry, was *Entry) error {
	switch e.Kind {
	case File:
		f, err := from.Open(e)
		if err != nil {
			return err
		}
		defer func() { _ = f.Close() }()
		return to.Put(e, was, f)
	case Git:
		folder, name, err := from.parent(e.Path, false)
		if err != nil {
			return err
		}
		defer func() { _ = folder.Close() }()
		sub, err := enter(folder, name)
		if err != nil {
			return err
		}
		g, _, err := from.readGit(ctx, sub, &gitSeen{})
		_ = sub.Close()
		if err != nil {
			return err
		}
		return to.PutGit(ctx, e, was, g.list(), "", func(m Member) (io.ReadCloser, error) { return from.OpenMember(e.Path, m) })
	}
	return to.Put(e, was, nil)
}

// tookOne notes what became of a step on the Mac.
func (s *Sync) tookOne(t step, err error, r *result) {
	switch {
	case err == nil:
		s.status.Took++
		delete(s.allowed, t.path)
		s.taken.set(t.path, t.put)
		if t.put == nil {
			s.base.drop(t.path)
			if t.was.Kind != Folder {
				s.deletes = append(s.deletes, time.Now())
			}
			return
		}
		s.base.set(t.path, t.put)
	case codeOf(err) == NotEmpty && t.put == nil:
		s.base.drop(t.path)
	case t.put != nil && s.mac.clash(t.path):
		r.failed++
		s.hold(*t.put, held{why: "the Mac has another file there whose name is the same to its disk"})
	case codeOf(err) == Changed:
		r.failed++
	default:
		r.failed++
		if t.put != nil {
			s.hold(*t.put, held{why: err.Error(), until: time.Now().Add(time.Minute)})
		} else {
			s.status.Left[t.path] = err.Error()
		}
	}
}

func (s *Sync) hold(e Entry, h held) {
	s.kept[version(e)] = h
	s.status.Left[e.Path] = h.why
}

// takeGit takes a folder `.git` of the run into a tree. All of it is hostile input. broke is an error of the stream.
func (s *Sync) takeGit(ctx context.Context, w *wire, to *Tree, e Entry, was *Entry, before func() error) (err, broke error) { //nolint:revive,staticcheck // as in takeOne
	if err := errors.Join(w.say(question{Do: doMembers, Entry: &e}), w.w.Flush()); err != nil {
		return nil, err
	}
	members, err := w.members(0)
	if err != nil {
		var r *Refused
		if errors.As(err, &r) {
			return err, nil
		}
		return nil, err
	}
	var size int64
	for _, m := range members {
		if err := m.check(); err != nil {
			return err, nil
		}
		size += m.Size
	}
	if s.took+size > mostTaken {
		return refuse(NotAllowed, "the run has sent too much"), nil
	}
	missing, err := to.Missing(ctx, e.Path, members)
	if err != nil {
		return err, nil
	}
	if before != nil {
		if err := before(); err != nil {
			return err, nil
		}
	}
	broke = both(w, func() error {
		for _, m := range missing {
			if err := w.say(question{Do: doMember, Entry: &e, Member: &m}); err != nil {
				return err
			}
		}
		return nil
	}, func() error {
		next := 0
		var lost error
		one := func(m Member) (io.ReadCloser, error) {
			next++
			var a answer
			if lost = w.hear(&a); lost != nil {
				return nil, lost
			}
			if err := a.err(); err != nil {
				return nil, refuse(Changed, "%s is another one by now", e.Path)
			}
			s.took += m.Size
			return &heard{pieces{w: w, room: m.Size}, &lost}, nil
		}
		err = to.PutGit(ctx, e, was, members, "", func(m Member) (io.ReadCloser, error) {
			if next == len(missing) || missing[next].Path != m.Path {
				return nil, refuse(Changed, "%s is another one by now", e.Path)
			}
			return one(m)
		})
		for lost == nil && next < len(missing) {
			if c, err := one(missing[next]); err == nil {
				_ = c.Close()
			}
		}
		return lost
	})
	return err, broke
}

// keepTheirs puts the version of the run beside, for each conflict: the run may be gone before the person decides.
func (s *Sync) keepTheirs(ctx context.Context, w *wire) error {
	for _, p := range s.status.Conflicts {
		e := at(s.box, p)
		if e == nil || s.kept[version(*e)].why == keptBeside {
			continue
		}
		folder, name, err := s.theirs.parent(p, true)
		if err != nil {
			continue
		}
		err = folder.RemoveAll(name)
		_ = folder.Close()
		if err != nil {
			continue
		}
		var broke error
		switch e.Kind {
		case Git:
			err, broke = s.takeGit(ctx, w, s.theirs, *e, nil, nil)
		case File:
			if err := errors.Join(w.say(question{Do: doGet, Entry: e}), w.w.Flush()); err != nil {
				return err
			}
			var a answer
			if err := w.hear(&a); err != nil {
				return err
			}
			if a.err() != nil {
				continue
			}
			content := &pieces{w: w, room: e.Size}
			s.took += e.Size
			err = s.theirs.Put(*e, nil, content)
			broke = content.Close()
		default:
			err = s.theirs.Put(*e, nil, nil)
		}
		if broke != nil {
			return broke
		}
		if err == nil {
			s.kept[version(*e)] = held{why: keptBeside, until: time.Now()}
		}
	}
	return nil
}

const keptBeside = "a copy of it is beside"

// Undo gives the folder dir back what the run took from it, and takes away what the run made. A thing that somebody changed
// after the run did stays, and its path is returned. Nobody else may use the state folder then.
func (s *Sync) Undo(ctx context.Context) (stays []string, err error) {
	paths := map[string]bool{}
	for p := range s.taken.all {
		paths[p] = true
	}
	var steps []step
	for _, p := range sorted(paths) {
		was, mine := s.before.there(p), s.taken.all[p]
		found := s.mac.there(p)
		switch {
		case same(found, was):
			s.taken.drop(p)
		case !same(found, mine):
			stays = append(stays, p)
		default:
			steps = append(steps, step{p, was, found})
		}
	}
	for _, t := range order(steps) {
		if t.put == nil {
			err = s.mac.Delete(*t.was)
		} else {
			err = copyOne(ctx, s.before, s.mac, *t.put, t.was)
		}
		if err != nil {
			stays = append(stays, t.path)
			continue
		}
		s.taken.drop(t.path)
	}
	return stays, s.taken.flush()
}

// there is the thing at p, or nil.
func (t *Tree) there(p string) *Entry {
	folder, name, err := t.parent(p, false)
	if err != nil {
		return nil
	}
	defer func() { _ = folder.Close() }()
	e, err := t.at(folder, name, p)
	if err != nil {
		return nil
	}
	return e
}
