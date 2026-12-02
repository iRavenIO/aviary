// Package tree compares a baseline tree with a checkpoint tree (spec 9.6, plan rulings H9,
// H11 to H15). It reads both trees with lstat, never follows a link, never opens anything
// but a regular file, and never starts a process.
package tree

import (
	"bytes"
	"encoding/base64"
	"errors"
	"io/fs"
	"os"
	"runtime"
	"sort"
	"strings"
	"sync"
	"testing/fstest"
	"unicode/utf8"

	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/wire"
)

// Ignorer answers whether the base tree's ignore files ignore a path.
type Ignorer interface {
	Ignored(path string, isDir bool) bool
}

// Checks are the content checks of task 2, passed in by main.
type Checks struct {
	IsBinary   func([]byte) bool
	TextHidden func([]byte) bool
	NameHidden func(string) bool
	HoldsToken func(name string, content []byte) bool
	LoadIgnore func(fs.FS) (Ignorer, error)
}

// Options for one comparison.
type Options struct {
	Base, Head string
	Start      wire.Start
	Checks     Checks
	// Workers hash files at the same time; zero uses one per CPU.
	Workers int
}

// LargeBytes is the size over which a file is flagged `large` (spec 9.6: 5 MB).
// Spec is silent on MB: 5 MiB.
const LargeBytes = 5 << 20

// bigBytes is the size over which only one file at a time is read into memory.
const bigBytes = 8 << 20

// Reasons a change is never applied (plan ruling H12).
const (
	ReasonSymlink     = "a symbolic link is never applied"
	ReasonSpecial     = "a special file is never applied"
	ReasonTypeChanged = "a change of file type is never applied"
	ReasonBadName     = "the name is not valid UTF-8"
	ReasonLongName    = "a name is longer than 255 bytes"
)

var bom = []byte{0xEF, 0xBB, 0xBF}

// result is what the hashing step finds for one path.
type result struct {
	baseHash, headHash string
	binary, hidden     bool
}

// Compare walks both trees and returns the change records sorted by path, and the summary.
// A passed limit gives a *wire.LimitError.
func Compare(opts Options) ([]wire.Change, wire.Summary, error) {
	limits := opts.Start.Limits.Effective()
	base, err := walkSide(&opts, limits, opts.Base, false)
	if err != nil {
		return nil, wire.Summary{}, err
	}
	defer func() { _ = base.root.Close() }()
	head, err := walkSide(&opts, limits, opts.Head, true)
	if err != nil {
		return nil, wire.Summary{}, err
	}
	defer func() { _ = head.root.Close() }()
	c := &comparer{opts: &opts, base: base, head: head, results: map[string]*result{}}
	c.loadIgnore()
	if err := c.hashAll(); err != nil {
		return nil, wire.Summary{}, err
	}
	changes := c.build()
	sum := wire.Summary{Type: wire.TypeSummary, BaseEntries: base.count, HeadEntries: head.count}
	for _, ch := range changes {
		sum.Changes++
		switch ch.Kind {
		case wire.KindAdded:
			sum.Added++
		case wire.KindModified:
			sum.Modified++
		case wire.KindModeChanged:
			sum.ModeChanged++
		case wire.KindDeleted:
			sum.Deleted++
		case wire.KindRenamed:
			sum.Renamed++
		case wire.KindTypeChanged:
			sum.TypeChanged++
		}
		if hasFlag(ch.Flags, wire.FlagIgnored) {
			sum.Ignored++
		}
		if hasFlag(ch.Flags, wire.FlagNotAppliable) {
			sum.NotAppliable++
		}
	}
	sum.Excluded = c.excluded
	return changes, sum, nil
}

func walkSide(opts *Options, limits wire.Limits, dir string, head bool) (*side, error) {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	s := &side{root: root, entries: map[string]*entry{}, dirs: map[string]Info{},
		ignoreFiles: map[string][]byte{}}
	w := &walker{opts: opts, limits: limits, ex: newExcluder(opts.Start.Exclude), head: head, s: s,
		vmLocal: map[string]bool{}, aviary: map[string]bool{}}
	for _, n := range opts.Start.VMLocal {
		w.vmLocal[n] = true
	}
	for _, p := range opts.Start.AviaryFiles {
		w.aviary[p] = true
	}
	if err := w.walk(); err != nil {
		_ = root.Close()
		return nil, err
	}
	return s, nil
}

type comparer struct {
	opts       *Options
	base, head *side
	results    map[string]*result
	ignorer    Ignorer
	ignoredDir map[string]bool
	excluded   int
}

func (c *comparer) loadIgnore() {
	if c.opts.Checks.LoadIgnore == nil || len(c.base.ignoreFiles) == 0 {
		return
	}
	fsys := fstest.MapFS{}
	for p, content := range c.base.ignoreFiles {
		fsys[p] = &fstest.MapFile{Data: content, Mode: 0o644}
	}
	// A load error leaves nothing ignored: every change then shows, which is the safe side.
	if m, err := c.opts.Checks.LoadIgnore(fsys); err == nil && m != nil {
		c.ignorer = m
		c.ignoredDir = map[string]bool{}
	}
}

func (c *comparer) ignored(p string, isDir bool) bool {
	if c.ignorer == nil {
		return false
	}
	for i := 0; i < len(p); i++ {
		if p[i] != '/' {
			continue
		}
		dir := p[:i]
		v, ok := c.ignoredDir[dir]
		if !ok {
			v = c.ignorer.Ignored(dir, true)
			c.ignoredDir[dir] = v
		}
		if v {
			return true
		}
	}
	return c.ignorer.Ignored(p, isDir)
}

// quickEqual is the unchanged test of H9: same type, size, mode and modification time.
func quickEqual(a, b Info) bool {
	return a.Type == b.Type && a.Fmt == b.Fmt && a.Size == b.Size && a.Mode == b.Mode &&
		a.Mtime == b.Mtime && a.Rdev == b.Rdev
}

type job struct {
	path       string
	base, head *entry
}

// hashAll hashes every regular file whose change H9 cannot rule out, in parallel.
func (c *comparer) hashAll() error {
	var jobs []job
	for p, h := range c.head.entries {
		if h.excluded != "" || h.Type != Regular {
			continue
		}
		b := c.base.entries[p]
		if b != nil && b.Type == Regular && quickEqual(b.Info, h.Info) {
			continue
		}
		if b != nil && b.Type != Regular {
			continue // typeChanged: no hash is needed
		}
		jobs = append(jobs, job{path: p, base: b, head: h})
	}
	for p, b := range c.base.entries {
		if b.Type == Regular && c.head.entries[p] == nil {
			jobs = append(jobs, job{path: p, base: b})
		}
	}
	// Jobs are grouped by folder: each group opens its folder once on each side.
	sort.Slice(jobs, func(i, k int) bool {
		di, ni := splitPath(jobs[i].path)
		dk, nk := splitPath(jobs[k].path)
		if di != dk {
			return di < dk
		}
		return ni < nk
	})
	var groups [][2]int
	for i := 0; i < len(jobs); {
		dir, _ := splitPath(jobs[i].path)
		k := i + 1
		for k < len(jobs) {
			if d, _ := splitPath(jobs[k].path); d != dir {
				break
			}
			k++
		}
		groups = append(groups, [2]int{i, k})
		i = k
	}
	workers := c.opts.Workers
	if workers <= 0 {
		workers = runtime.GOMAXPROCS(0)
	}
	results := make([]*result, len(jobs))
	var (
		wg       sync.WaitGroup
		bigMu    sync.Mutex
		errOnce  sync.Once
		firstErr error
	)
	next := make(chan [2]int)
	for range workers {
		wg.Go(func() {
			for g := range next {
				if err := c.hashGroup(jobs[g[0]:g[1]], results[g[0]:g[1]], &bigMu); err != nil {
					errOnce.Do(func() { firstErr = err })
				}
			}
		})
	}
	for _, g := range groups {
		next <- g
	}
	close(next)
	wg.Wait()
	if firstErr != nil {
		return firstErr
	}
	for i, j := range jobs {
		c.results[j.path] = results[i]
	}
	return nil
}

// hashGroup hashes the jobs of one folder.
func (c *comparer) hashGroup(jobs []job, results []*result, bigMu *sync.Mutex) error {
	dir, _ := splitPath(jobs[0].path)
	var baseDir, headDir *os.Root
	defer func() {
		for _, r := range []*os.Root{baseDir, headDir} {
			if r != nil {
				_ = r.Close()
			}
		}
	}()
	for i, j := range jobs {
		var err error
		if j.base != nil && baseDir == nil {
			if baseDir, err = c.base.openDir(dir); err != nil {
				return err
			}
		}
		if j.head != nil && headDir == nil {
			if headDir, err = c.head.openDir(dir); err != nil {
				return err
			}
		}
		if results[i], err = c.hashOne(j, baseDir, headDir, bigMu); err != nil {
			return err
		}
	}
	return nil
}

func (c *comparer) hashOne(j job, baseDir, headDir *os.Root, bigMu *sync.Mutex) (*result, error) {
	_, name := splitPath(j.path)
	if (j.base != nil && j.base.Size > bigBytes) || (j.head != nil && j.head.Size > bigBytes) {
		bigMu.Lock()
		defer bigMu.Unlock()
	}
	r := &result{}
	var baseContent, headContent []byte
	var err error
	if j.base != nil {
		if r.baseHash, baseContent, err = ReadRegular(baseDir, name, j.base.Info, MaxContentBytes); err != nil {
			return nil, err
		}
	}
	if j.head != nil {
		if r.headHash, headContent, err = ReadRegular(headDir, name, j.head.Info, MaxContentBytes); err != nil {
			return nil, err
		}
	}
	switch {
	case j.head == nil:
		r.binary = c.isBinary(baseContent, j.base.Size)
	case r.baseHash != r.headHash:
		r.binary = c.isBinary(headContent, j.head.Size)
		if !r.binary {
			r.hidden = c.hiddenInNewLines(baseContent, headContent)
		}
	}
	return r, nil
}

func (c *comparer) isBinary(content []byte, size int64) bool {
	if size > MaxContentBytes {
		return true
	}
	return c.opts.Checks.IsBinary != nil && c.opts.Checks.IsBinary(content)
}

// hiddenInNewLines looks for hidden characters in the head lines that the base does not
// hold (H15: "in the added or changed lines"). A byte order mark opens the file without a
// flag; at the start of any later line it is flagged.
func (c *comparer) hiddenInNewLines(base, head []byte) bool {
	if c.opts.Checks.TextHidden == nil {
		return false
	}
	old := map[string]struct{}{}
	for line := range bytes.SplitSeq(base, []byte{'\n'}) {
		old[string(line)] = struct{}{}
	}
	i := 0
	for line := range bytes.SplitSeq(head, []byte{'\n'}) {
		first := i == 0
		i++
		if _, ok := old[string(line)]; ok {
			continue
		}
		if !first && bytes.HasPrefix(line, bom) {
			return true
		}
		if c.opts.Checks.TextHidden(line) {
			return true
		}
	}
	return false
}

func hasFlag(flags []string, f string) bool {
	for _, x := range flags {
		if x == f {
			return true
		}
	}
	return false
}

func typeName(t Type) string {
	switch t {
	case Regular:
		return wire.EntryFile
	case Symlink:
		return wire.EntrySymlink
	case Special:
		return wire.EntrySpecial
	}
	return ""
}

// record is a change with its raw path, for sorting.
type record struct {
	path string
	ch   wire.Change
}

func mode(e *entry) *uint32 {
	m := e.Mode & 0o777
	return &m
}

func size(e *entry) *int64 {
	s := e.Size
	return &s
}

func (c *comparer) build() []wire.Change {
	var recs []record
	paths := map[string]bool{}
	for p := range c.base.entries {
		paths[p] = true
	}
	for p := range c.head.entries {
		paths[p] = true
	}
	var deleted, added []string
	for p := range paths {
		b, h := c.base.entries[p], c.head.entries[p]
		switch {
		case h != nil && h.excluded != "":
			// Excluded names created by the agent: the name only, no hash (H12, AI-12).
			c.excluded++
			ch := wire.Change{Kind: wire.KindAdded, HeadType: typeName(h.Type)}
			if b != nil {
				// An auth file of the base without a token that now holds one.
				ch.Kind, ch.BaseType = wire.KindModified, typeName(b.Type)
			}
			c.notAppliable(&ch, h.excluded)
			recs = append(recs, c.finish(p, "", ch, h.Type == Dir))
		case b == nil:
			if h.Type == Regular && h.Size > 0 {
				added = append(added, p)
				continue
			}
			recs = append(recs, c.addedRec(p, h))
		case h == nil:
			if b.Type == Regular && b.Size > 0 {
				deleted = append(deleted, p)
				continue
			}
			recs = append(recs, c.deletedRec(p, b))
		default:
			if rec, ok := c.bothRec(p, b, h); ok {
				recs = append(recs, rec)
			}
		}
	}
	recs = append(recs, c.renames(deleted, added)...)
	sort.Slice(recs, func(i, j int) bool { return recs[i].path < recs[j].path })
	out := make([]wire.Change, len(recs))
	for i, r := range recs {
		out[i] = r.ch
	}
	return out
}

func (c *comparer) addedRec(p string, h *entry) record {
	ch := wire.Change{Kind: wire.KindAdded, HeadType: typeName(h.Type), HeadMode: mode(h), HeadSize: size(h)}
	switch h.Type {
	case Regular:
		r := c.results[p]
		if r == nil {
			r = &result{}
		}
		ch.HeadHash = r.headHash
		if h.Mode&0o111 != 0 {
			ch.Flags = append(ch.Flags, wire.FlagExecutableAdded)
		}
		c.contentFlags(&ch, h, r)
	case Symlink:
		ch.Flags = append(ch.Flags, wire.FlagSymlink)
		c.notAppliable(&ch, ReasonSymlink)
	case Special:
		ch.Flags = append(ch.Flags, wire.FlagSpecial)
		c.notAppliable(&ch, ReasonSpecial)
	}
	return c.finish(p, "", ch, false)
}

func (c *comparer) deletedRec(p string, b *entry) record {
	ch := wire.Change{Kind: wire.KindDeleted, BaseType: typeName(b.Type), BaseMode: mode(b), BaseSize: size(b)}
	switch b.Type {
	case Regular:
		if r := c.results[p]; r != nil {
			ch.BaseHash = r.baseHash
			if r.binary {
				ch.Flags = append(ch.Flags, wire.FlagBinary)
			}
		}
	case Symlink:
		ch.Flags = append(ch.Flags, wire.FlagSymlink)
		c.notAppliable(&ch, ReasonSymlink)
	case Special:
		ch.Flags = append(ch.Flags, wire.FlagSpecial)
		c.notAppliable(&ch, ReasonSpecial)
	}
	return c.finish(p, "", ch, false)
}

func (c *comparer) bothRec(p string, b, h *entry) (record, bool) {
	ch := wire.Change{BaseType: typeName(b.Type), HeadType: typeName(h.Type),
		BaseMode: mode(b), HeadMode: mode(h), BaseSize: size(b), HeadSize: size(h)}
	if b.Type != h.Type || (b.Type == Special && b.Fmt != h.Fmt) {
		ch.Kind = wire.KindTypeChanged
		c.typeFlags(&ch, b, h)
		c.notAppliable(&ch, ReasonTypeChanged)
		return c.finish(p, "", ch, false), true
	}
	switch b.Type {
	case Regular:
		if quickEqual(b.Info, h.Info) {
			return record{}, false
		}
		r := c.results[p]
		ch.BaseHash, ch.HeadHash = r.baseHash, r.headHash
		if b.Mode&0o111 == 0 && h.Mode&0o111 != 0 {
			ch.Flags = append(ch.Flags, wire.FlagExecutableAdded)
		}
		switch {
		case r.baseHash != r.headHash:
			ch.Kind = wire.KindModified
			c.contentFlags(&ch, h, r)
		case b.Mode&0o777 != h.Mode&0o777:
			ch.Kind = wire.KindModeChanged
		default:
			return record{}, false
		}
	case Symlink:
		if b.target == h.target {
			return record{}, false
		}
		ch.Kind = wire.KindModified
		ch.Flags = append(ch.Flags, wire.FlagSymlink)
		c.notAppliable(&ch, ReasonSymlink)
	case Special:
		if quickEqual(b.Info, h.Info) {
			return record{}, false
		}
		ch.Kind = wire.KindModified
		ch.Flags = append(ch.Flags, wire.FlagSpecial)
		c.notAppliable(&ch, ReasonSpecial)
	}
	return c.finish(p, "", ch, false), true
}

func (c *comparer) typeFlags(ch *wire.Change, b, h *entry) {
	if b.Type == Symlink || h.Type == Symlink {
		ch.Flags = append(ch.Flags, wire.FlagSymlink)
	}
	if b.Type == Special || h.Type == Special {
		ch.Flags = append(ch.Flags, wire.FlagSpecial)
	}
}

func (c *comparer) contentFlags(ch *wire.Change, h *entry, r *result) {
	if h.Size > LargeBytes {
		ch.Flags = append(ch.Flags, wire.FlagLarge)
	}
	if r.binary {
		ch.Flags = append(ch.Flags, wire.FlagBinary)
	}
	if r.hidden {
		ch.Flags = append(ch.Flags, wire.FlagHiddenChars)
	}
}

// renames pairs deleted and added files of equal hash (H11). Pairs are made in path order
// within one hash, so the result is deterministic. Empty files are never paired, and
// neither is a path with a folder above or below the other, since the apply order of H19
// could not write such a pair.
func (c *comparer) renames(deleted, added []string) []record {
	sort.Strings(deleted)
	sort.Strings(added)
	byHash := map[string][]string{}
	for _, p := range deleted {
		h := c.results[p].baseHash
		byHash[h] = append(byHash[h], p)
	}
	used := map[string]bool{}
	var recs []record
	for _, p := range added {
		h := c.head.entries[p]
		r := c.results[p]
		from := ""
		for _, old := range byHash[r.headHash] {
			if !used[old] && !nested(old, p) {
				from = old
				break
			}
		}
		if from == "" {
			recs = append(recs, c.addedRec(p, h))
			continue
		}
		used[from] = true
		b := c.base.entries[from]
		ch := wire.Change{Kind: wire.KindRenamed, BaseType: wire.EntryFile, HeadType: wire.EntryFile,
			BaseHash: r.headHash, HeadHash: r.headHash, BaseMode: mode(b), HeadMode: mode(h),
			BaseSize: size(b), HeadSize: size(h)}
		if b.Mode&0o111 == 0 && h.Mode&0o111 != 0 {
			ch.Flags = append(ch.Flags, wire.FlagExecutableAdded)
		}
		if h.Size > LargeBytes {
			ch.Flags = append(ch.Flags, wire.FlagLarge)
		}
		if r.binary {
			ch.Flags = append(ch.Flags, wire.FlagBinary)
		}
		recs = append(recs, c.finish(p, from, ch, false))
	}
	for _, p := range deleted {
		if !used[p] {
			recs = append(recs, c.deletedRec(p, c.base.entries[p]))
		}
	}
	return recs
}

func nested(a, b string) bool {
	return strings.HasPrefix(b, a+"/") || strings.HasPrefix(a, b+"/")
}

func (c *comparer) notAppliable(ch *wire.Change, reason string) {
	if !hasFlag(ch.Flags, wire.FlagNotAppliable) {
		ch.Flags = append(ch.Flags, wire.FlagNotAppliable)
		ch.Reason = reason
	}
}

// finish sets the path fields, the path flags and the ignored flag.
func (c *comparer) finish(p, from string, ch wire.Change, isDir bool) record {
	ch.Type = wire.TypeChange
	for _, q := range []string{p, from} {
		if q == "" {
			continue
		}
		if !utf8.ValidString(q) {
			c.notAppliable(&ch, ReasonBadName)
			if !hasFlag(ch.Flags, wire.FlagHiddenChars) {
				ch.Flags = append(ch.Flags, wire.FlagHiddenChars)
			}
		} else if c.opts.Checks.NameHidden != nil && c.opts.Checks.NameHidden(q) &&
			!hasFlag(ch.Flags, wire.FlagHiddenChars) {
			ch.Flags = append(ch.Flags, wire.FlagHiddenChars)
		}
		for part := range strings.SplitSeq(q, "/") {
			if len(part) > wire.MaxNameBytes {
				c.notAppliable(&ch, ReasonLongName)
			}
		}
	}
	ch.Path, ch.PathBase64 = encodePath(p)
	ch.From, ch.FromBase64 = encodePath(from)
	if c.ignored(p, isDir) {
		ch.Flags = append(ch.Flags, wire.FlagIgnored)
	}
	return record{path: p, ch: ch}
}

func encodePath(p string) (string, string) {
	if p == "" || utf8.ValidString(p) {
		return p, ""
	}
	return "", base64.StdEncoding.EncodeToString([]byte(p))
}

// IsLimit reports whether err is a passed limit.
func IsLimit(err error) (*wire.LimitError, bool) {
	var le *wire.LimitError
	ok := errors.As(err, &le)
	return le, ok
}
