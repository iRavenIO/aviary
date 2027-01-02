package live

import (
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/files/exclude"
)

const (
	// mostTaken is what one run may write into the folder of the person.
	mostTaken = 20 << 30
	// From this on deletions wait for the person: so many in a minute, or so many when they are more than half of all files.
	mostDeletes = 100
	halfDeletes = 10
	// lastWait is how long the end of a run waits for a file that is still written or does not come, and firstWait how long
	// the program waits to start when something on the Mac is written all the time.
	lastWait  = 15 * time.Second
	firstWait = 10 * time.Second
)

// Sync is the side on the Mac.
type Sync struct {
	// Dir is the project folder of the person, and State a folder outside of it.
	Dir, State string
	// Exclude are the names that stay on their side.
	Exclude []string
	// Pause is the time between two looks. 0: two seconds, and more for a large folder.
	Pause time.Duration
	// Told gets the status after each look.
	Told func(Status)

	mac, before, theirs *Tree
	base, sent, taken   *journal
	locks               []*os.File
	box                 map[string]Entry
	boxLook             *Look // only for what is unclear
	kept                map[string]held
	allowed             map[string]bool
	chosen              map[string]*Entry // what of the run the person took of files that start a program
	took                int64
	deletes             []time.Time
	status              Status
}

// held is why a thing of the run does not come now.
type held struct {
	why   string
	until time.Time // zero: as long as the disk has another file there under nearly the same name
}

// Open prepares the folders. Close gives them back. One Sync at a time has them: the next one gets ErrBusy.
func (s *Sync) Open(ctx context.Context) error {
	list, err := exclude.New(s.Exclude)
	if err != nil {
		return err
	}
	dir, err := filepath.EvalSymlinks(s.Dir)
	if err != nil {
		return err
	}
	state, err := resolved(s.State)
	if err != nil {
		return err
	}
	if rel, err := filepath.Rel(dir, state); err != nil || rel != ".." && !strings.HasPrefix(rel, "../") {
		return errors.New("live: the state folder is inside the project folder")
	}
	if err := os.MkdirAll(state, 0o700); err != nil {
		return err
	}
	for _, name := range []string{beforeDir, theirsDir} {
		if err := os.MkdirAll(filepath.Join(state, name), 0o700); err != nil {
			return err
		}
	}
	for _, d := range []string{dir, state} {
		f, err := hold(d)
		if err != nil {
			return errors.Join(err, s.Close())
		}
		s.locks = append(s.locks, f)
	}
	none := exclude.List{}
	if s.mac, err = NewTree(dir, list); err == nil {
		if s.before, err = NewTree(filepath.Join(state, beforeDir), none); err == nil {
			s.theirs, err = NewTree(filepath.Join(state, theirsDir), none)
		}
	}
	if err == nil {
		err = s.mac.keepsNames()
	}
	if err == nil {
		err = s.mac.Sweep(ctx)
	}
	if err == nil {
		s.base, err = openJournal(filepath.Join(state, baseFile))
	}
	if err == nil {
		s.sent, err = openJournal(filepath.Join(state, sentFile))
	}
	if err == nil {
		s.taken, err = openJournal(filepath.Join(state, takenFile))
	}
	if err != nil {
		return errors.Join(err, s.Close())
	}
	s.kept, s.allowed, s.chosen, s.status = map[string]held{}, map[string]bool{}, map[string]*Entry{}, Status{}
	return nil
}

// resolved follows the links in a path whose end may not be there yet.
func resolved(name string) (string, error) {
	name, err := filepath.Abs(name)
	if err != nil {
		return "", err
	}
	for rest := ""; ; name, rest = filepath.Dir(name), filepath.Join(filepath.Base(name), rest) {
		there, err := filepath.EvalSymlinks(name)
		if err == nil {
			return filepath.Join(there, rest), nil
		}
		if !errors.Is(err, fs.ErrNotExist) || name == filepath.Dir(name) {
			return "", err
		}
	}
}

// Close gives back what Open took.
func (s *Sync) Close() error {
	var errs []error
	for _, t := range []*Tree{s.mac, s.before, s.theirs} {
		if t != nil {
			errs = append(errs, t.Close())
		}
	}
	for _, j := range []*journal{s.base, s.sent, s.taken} {
		if j != nil {
			errs = append(errs, j.close())
		}
	}
	for _, f := range s.locks {
		errs = append(errs, f.Close())
	}
	s.mac, s.before, s.theirs, s.base, s.sent, s.taken, s.locks = nil, nil, nil, nil, nil, nil, nil
	return errors.Join(errs...)
}

// keepsNames says whether the disk gives a name back as it was written. Some write letters with accents in another way,
// and then a file would look deleted and new at once.
func (t *Tree) keepsNames() error {
	name := hidden + "\u00e9"
	_ = t.root.Remove(name)
	f, err := t.root.Create(name)
	if err != nil {
		return err
	}
	_ = f.Close()
	defer func() { _ = t.root.Remove(name) }()
	names, err := namesIn(t.root)
	if err == nil && !slices.Contains(names, name) {
		err = errors.New("live: the disk of the project folder changes the letters of names, so a live copy is not possible there")
	}
	return err
}

// Run keeps both sides the same over c until the phase of the run is over, and returns it. After PhaseLast all is done.
// After an error the stream is over. In both cases Run can be called again with the next stream.
func (s *Sync) Run(ctx context.Context, c io.ReadWriteCloser) (phase string, err error) {
	defer context.AfterFunc(ctx, func() { _ = c.Close() })()
	w := newWire(c)
	s.box = map[string]Entry{}
	began := time.Now()
	for first := true; ; first = false {
		looked := time.Now()
		r, err := s.round(ctx, w, first)
		err = errors.Join(err, s.base.flush(), s.sent.flush(), s.taken.flush())
		if err != nil {
			return "", errors.Join(err, ctx.Err())
		}
		quiet, waited := r.steps == 0 && !r.busy, time.Since(began)
		over := r.phase == PhaseFirst && (quiet || waited > firstWait && r.steps == 0) ||
			r.phase == PhaseLast && (quiet || waited > lastWait)
		s.status.Done = over && r.phase == PhaseLast
		s.tell()
		if over {
			return r.phase, s.end(w)
		}
		pause := s.Pause
		switch {
		case pause != 0:
		case r.phase == PhaseFirst:
			pause = 200 * time.Millisecond
		case r.phase == PhaseLast || !quiet:
			pause = time.Second
		default:
			pause = min(max(2*time.Second, 10*time.Since(looked)), 3*time.Second)
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(pause):
		}
	}
}

func (s *Sync) tell() {
	_ = writeJSON(filepath.Join(s.State, statusFile), s.status)
	if s.Told != nil {
		s.Told(s.status)
	}
}

// end tells the run that its phase is over.
func (s *Sync) end(w *wire) error {
	if err := errors.Join(w.say(question{Do: doDone}), w.w.Flush()); err != nil {
		return err
	}
	var a answer
	if err := w.hear(&a); err != nil {
		return err
	}
	return a.err()
}

// result is what one look led to.
type result struct {
	steps, failed int
	busy          bool
	phase         string
}

// step is one thing to do on one side: put is what shall be there, and was what is there.
type step struct {
	path     string
	put, was *Entry
}

func (s step) deletes(folder bool) bool {
	return s.put == nil && s.was != nil && (s.was.Kind == Folder) == folder
}

func (s *Sync) round(ctx context.Context, w *wire, first bool) (result, error) {
	q := question{Do: doLook}
	if first {
		q.Exclude = s.Exclude
	}
	if err := errors.Join(w.say(q), w.w.Flush()); err != nil {
		return result{}, err
	}
	mac, err := s.mac.Look(ctx)
	if err != nil {
		return result{}, err
	}
	phase, err := s.hearLook(w)
	if err != nil {
		return result{}, err
	}
	s.status.At, s.status.Files = time.Now().UTC(), len(mac.Entries)
	r := result{phase: phase}
	toMac, toBox := s.decide(mac, &r)
	r.steps = len(toMac) + len(toBox)
	if r.steps == 0 && !r.busy && !s.status.Waiting() {
		s.status.Equal = s.status.At
	}
	if err := s.toBox(ctx, w, mac, toBox, &r); err != nil {
		return r, err
	}
	if err := s.toMac(ctx, w, toMac, &r); err != nil {
		return r, err
	}
	return r, s.keepTheirs(ctx, w)
}

// hearLook takes the news of the run. All of it is hostile input.
func (s *Sync) hearLook(w *wire) (phase string, err error) {
	s.boxLook = &Look{unclear: map[string]string{}}
	for {
		var a answer
		if err := w.hear(&a); err != nil {
			return "", err
		}
		if err := a.err(); err != nil {
			return "", err
		}
		for _, e := range a.Entries {
			if err := e.check(); err != nil {
				return "", err
			}
			s.box[e.Path] = e
		}
		for _, p := range a.Gone {
			delete(s.box, p)
		}
		for p, why := range a.Unclear {
			if checkPath(p) == nil {
				s.boxLook.unclear[p] = why[:min(len(why), 200)]
			}
		}
		s.boxLook.closed = append(s.boxLook.closed, a.Closed...)
		if len(s.box) > mostEntries || len(s.boxLook.unclear) > mostEntries || len(s.boxLook.closed) > mostEntries {
			return "", errors.New("live: the run has too many files")
		}
		if !a.More {
			return a.Phase, nil
		}
	}
}

// decide compares the three lists.
func (s *Sync) decide(mac *Look, r *result) (toMac, toBox []step) {
	st := &s.status
	st.Left = map[string]string{}
	conflicts, blocked, all := map[string]bool{}, map[string]bool{}, map[string]bool{}
	for p := range mac.Entries {
		all[p] = true
	}
	for p := range s.box {
		all[p] = true
	}
	for p := range s.base.all {
		all[p] = true
	}
	for p := range mac.unclear {
		all[p] = true
	}
	for p := range s.boxLook.unclear {
		all[p] = true
	}
	s.choose(mac)
	alive := map[string]bool{} // folders in which something stays
	live := func(p string) {
		for d := path.Dir(p); d != "." && !alive[d]; d = path.Dir(d) {
			alive[d] = true
		}
	}
	for _, p := range sorted(all) {
		if why := first(mac.Unclear(p), s.boxLook.Unclear(p)); why != "" {
			if strings.Contains(why, "just now") || strings.HasPrefix(why, "Git works") {
				r.busy = true
			} else {
				st.Left[p] = why
			}
			live(p)
			continue
		}
		if s.under(p, blocked) {
			live(p)
			continue
		}
		m, b, o := at(mac.Entries, p), at(s.box, p), s.base.all[p]
		if sent, is := s.sent.all[p]; is {
			// The line broke before the answer. What the run has now is what it got from here, and no change of its own.
			if same(b, sent) {
				if o = sent; o == nil {
					s.base.drop(p)
				} else {
					s.base.set(p, o)
				}
			}
			s.sent.drop(p)
		}
		switch {
		case same(m, b):
			if m == nil {
				s.base.drop(p)
				continue
			}
			if !same(m, o) {
				s.base.set(p, m)
			}
			live(p)
		case same(b, o), b == nil && !same(m, o):
			toBox = append(toBox, step{p, m, b})
			if m != nil {
				live(p)
			}
		case same(m, o), m == nil:
			if why := s.notTaken(b); why != "" {
				st.Left[p] = why
				blocked[p] = true
				live(p)
				continue
			}
			if startsPrograms(p) && !isFolder(m, b) && !s.looked(p, b) {
				conflicts[p], blocked[p] = true, true
				live(p)
				continue
			}
			toMac = append(toMac, step{p, b, m})
			if b != nil {
				live(p)
			}
		default:
			if why := s.notTaken(b); why != "" {
				st.Left[p] = why
				blocked[p] = true
				live(p)
				continue
			}
			conflicts[p], blocked[p] = true, true
			live(p)
		}
	}
	// A folder that one side deleted, and in which the other one has something new, comes back.
	back := func(steps, other []step) ([]step, []step) {
		return slices.DeleteFunc(steps, func(t step) bool {
			if t.put == nil && t.was.Kind == Folder && alive[t.path] {
				other = append(other, step{t.path, t.was, nil})
				return true
			}
			return false
		}), other
	}
	toMac, toBox = back(toMac, toBox)
	toBox, toMac = back(toBox, toMac)
	st.Conflicts = sorted(conflicts)
	toMac, st.RunDeletes = s.guard(toMac, true)
	toBox, st.MacDeletes = s.guard(toBox, false)
	return toMac, toBox
}

// starters are files of a project that an editor, a shell, an agent or Git of the Mac runs or obeys without being asked. They are those
// that the Direct mount of a run on the Mac protects (RunCoordinator.directProtectedPaths), at any depth.
var starters = []string{
	".gitmodules", ".gitattributes", ".claude", ".codex", ".cursor", ".factory", ".mcp.json", ".vscode", ".idea", ".zed",
	".husky", ".pre-commit-config.yaml", "lefthook.yml", ".lefthook.yml", ".envrc",
}

// startsPrograms says whether the run may change the thing at p on the Mac only after the person has said so.
func startsPrograms(p string) bool {
	for name := range strings.SplitSeq(p, "/") {
		if slices.ContainsFunc(starters, func(s string) bool { return strings.EqualFold(s, plain(name)) }) {
			return true
		}
	}
	return false
}

// looked says whether the person took this very version of the run. A later one waits again.
func (s *Sync) looked(p string, b *Entry) bool {
	took, is := s.chosen[p]
	return is && same(took, b)
}

// isFolder is for a folder that comes or goes: it starts nothing by itself, and what lies in it waits on its own.
func isFolder(m, b *Entry) bool {
	if b == nil {
		return m != nil && m.Kind == Folder
	}
	return b.Kind == Folder
}

func first(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func (s *Sync) under(p string, set map[string]bool) bool {
	for d := path.Dir(p); d != "."; d = path.Dir(d) {
		if set[d] {
			return true
		}
	}
	return false
}

// notTaken says why a thing of the run does not come to the Mac, or "".
func (s *Sync) notTaken(b *Entry) string {
	switch {
	case b == nil:
		return ""
	case s.mac.list.Name(b.Path) != "":
		return "a file with this name stays on its side"
	case b.Kind == Link && leadsOut(b.Path, b.Target):
		return "it is a link that leads out of the folder"
	case b.Size > MostFile && b.Kind == File:
		return "it is too large"
	case s.took+b.Size > mostTaken:
		return "the run has sent too much"
	}
	h, is := s.kept[version(*b)]
	if !is || h.until.IsZero() && s.mac.clash(b.Path) || time.Now().Before(h.until) {
		return h.why
	}
	delete(s.kept, version(*b))
	return ""
}

func version(e Entry) string { return e.Path + "\x00" + e.Kind + e.Sum + e.Target }

// guard holds deletions back that a person should see first.
func (s *Sync) guard(steps []step, mine bool) (go_ []step, wait []string) {
	now := time.Now()
	s.deletes = slices.DeleteFunc(s.deletes, func(t time.Time) bool { return now.Sub(t) > time.Minute })
	count, files := 0, 0
	for _, t := range steps {
		if t.deletes(false) && !s.allowed[t.path] {
			count++
		}
	}
	for _, e := range s.base.all {
		if e != nil && e.Kind != Folder {
			files++
		}
	}
	many := count >= halfDeletes && count*2 > files || mine && count+len(s.deletes) > mostDeletes
	full := map[string]bool{} // folders in which something waits
	for _, t := range steps {
		if t.deletes(false) && !s.allowed[t.path] && (many || mine && t.was.Kind == Git) {
			wait = append(wait, t.path)
			for d := path.Dir(t.path); d != "."; d = path.Dir(d) {
				full[d] = true
			}
		}
	}
	for _, t := range steps {
		if !slices.Contains(wait, t.path) && (!t.deletes(true) || !full[t.path]) {
			go_ = append(go_, t)
		}
	}
	return go_, wait
}

// choose does what the person decided.
func (s *Sync) choose(mac *Look) {
	for _, c := range choices(s.State) {
		about := func(all []string) []string {
			return slices.DeleteFunc(slices.Clone(all), func(p string) bool {
				return len(c.Paths) > 0 && !slices.Contains(c.Paths, p)
			})
		}
		for _, p := range about(s.status.Conflicts) {
			if c.Take == TakeMac {
				s.base.set(p, at(s.box, p))
			} else {
				s.base.set(p, at(mac.Entries, p))
				s.chosen[p] = at(s.box, p)
			}
		}
		for _, w := range []struct {
			paths []string
			by    string
		}{{s.status.RunDeletes, TakeRun}, {s.status.MacDeletes, TakeMac}} {
			for _, p := range about(w.paths) {
				if c.Take == w.by {
					s.allowed[p] = true
				} else {
					s.base.drop(p) // as if it were new, so it goes back to where it was deleted
				}
			}
		}
	}
}

// order puts deletions first, then what comes, a folder before what is in it, and the folders that go last.
func order(steps []step) []step {
	rank := func(t step) int {
		switch {
		case t.deletes(false):
			return 0
		case t.put == nil:
			return 3
		case t.put.Kind == Git:
			return 2
		}
		return 1
	}
	slices.SortStableFunc(steps, func(a, b step) int {
		if d := rank(a) - rank(b); d != 0 {
			return d
		}
		if rank(a) == 3 {
			return strings.Compare(b.path, a.path)
		}
		return strings.Compare(a.path, b.path)
	})
	return steps
}

// toBox gives the run what changed on the Mac. The questions go without waiting for the answers, since each would cost a
// way to the cluster and back.
func (s *Sync) toBox(ctx context.Context, w *wire, mac *Look, steps []step, r *result) error {
	steps = order(steps)
	var gits, asked []step
	for _, t := range steps {
		if t.put != nil && t.put.Kind == Git {
			gits = append(gits, t)
		} else {
			asked = append(asked, t)
		}
	}
	// Noted before it goes, for a line that breaks before the answer.
	for _, t := range steps {
		s.sent.set(t.path, t.put)
	}
	if err := s.sent.flush(); err != nil {
		return err
	}
	answers := make([]answer, len(asked))
	err := both(w, func() error {
		for _, t := range asked {
			if t.put == nil {
				if err := w.say(question{Do: doDelete, Was: t.was}); err != nil {
					return err
				}
				continue
			}
			var content io.ReadCloser = io.NopCloser(nothing{})
			if t.put.Kind == File {
				if f, err := s.mac.Open(*t.put); err == nil {
					content = f
				}
			}
			err := w.say(question{Do: doPut, Entry: t.put, Was: t.was})
			if err == nil && t.put.Kind == File {
				err = w.send(content)
			}
			_ = content.Close()
			if err != nil {
				return err
			}
		}
		return nil
	}, func() error {
		for i := range asked {
			if err := w.hear(&answers[i]); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	for i, t := range asked {
		s.gave(t, answers[i].err(), r)
	}
	for _, t := range gits {
		members := mac.Members[t.path]
		err := s.giveGit(w, t, members)
		var refused *Refused
		if err != nil && !errors.As(err, &refused) {
			return err
		}
		s.gave(t, err, r)
	}
	return ctx.Err()
}

// nothing is a content that cannot be read.
type nothing struct{}

func (nothing) Read([]byte) (int, error) { return 0, errors.New("live: it cannot be read") }

// gave notes what became of a step on the side of the run.
func (s *Sync) gave(t step, err error, r *result) {
	s.sent.drop(t.path)
	switch {
	case err == nil:
		s.status.Gave++
		delete(s.allowed, t.path)
		if t.put == nil {
			delete(s.box, t.path)
			s.base.drop(t.path)
			return
		}
		s.box[t.path] = *t.put
		s.base.set(t.path, t.put)
	case codeOf(err) == NotEmpty && t.put == nil:
		s.base.drop(t.path)
	default:
		r.failed++
		if codeOf(err) != Changed {
			s.status.Left[t.path] = err.Error()
		}
	}
}

func (s *Sync) giveGit(w *wire, t step, members []Member) error {
	q := question{Do: doGit, Entry: t.put, Was: t.was, Count: len(members), Config: s.mac.GitConfig(t.path)}
	if err := errors.Join(w.say(q), w.list(members), w.w.Flush()); err != nil {
		return err
	}
	missing, err := w.members(0)
	if err != nil {
		return err
	}
	mine := map[string]Member{}
	for _, m := range members {
		mine[m.Path] = m
	}
	var a answer
	err = both(w, func() error {
		for _, m := range missing {
			var content io.ReadCloser = io.NopCloser(nothing{})
			if mine[m.Path] == m { // the run may ask for nothing else
				if f, err := s.mac.OpenMember(t.path, m); err == nil {
					content = f
				}
			}
			err := w.send(content)
			_ = content.Close()
			if err != nil {
				return err
			}
		}
		return nil
	}, func() error { return w.hear(&a) })
	if err != nil {
		return err
	}
	return a.err()
}

// both asks and hears at the same time.
func both(w *wire, ask, hear func() error) error {
	heard := make(chan error, 1)
	go func() { heard <- hear() }()
	asked := errors.Join(ask(), w.w.Flush())
	if asked != nil {
		// The stream is broken. The one who hears sees it too.
		return errors.Join(asked, <-heard)
	}
	return <-heard
}
