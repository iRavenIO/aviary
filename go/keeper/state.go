package keeper

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/agentdef"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/files/archive"
	"github.com/iRavenIO/aviary/go/keeper/files"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// A saved state is what a later run needs to go on with the conversation of this one: the agent's own session files and the
// folder of the run. It is one archive of three parts: state.json, which says whose it is, and the folders home/ and files/.

const (
	stateForm  = 1
	stateAbout = "state.json"
	stateHome  = "home"
	stateFiles = "files"
	homeFolder = "/home/agent"
	// mostSession is how large the session files of a state are at most. They wait on the keeper's volume until all of them
	// were searched for keys.
	mostSession = 256 << 20
	// mostAbout is how large state.json is at most.
	mostAbout = 4 << 10
	// A list of files has a limit for its entries and for their names. This much of both is for what an archive adds.
	stateEntries, stateNames = 64, 64 << 10
)

// savedAbout is state.json.
type savedAbout struct {
	Form    int    `json:"form"`
	Agent   string `json:"agent"`
	Version string `json:"version"`
	Session string `json:"session"`
}

// notKept says for people why there is no state.
type notKept string

func (n notKept) Error() string { return string(n) }

// Files that can hold a sign-in never go into a state, wherever in the agent's folders they are.
var signInNames = []string{".credentials.json", "credentials.json", "auth.json", "credentials", ".netrc", ".git-credentials", ".npmrc", ".pypirc"}

// keyForms is what a key of a usual service looks like. Each begins where no other word goes on, and has so much that a text
// without a key does not fit by chance.
var keyForms = regexp.MustCompile(`(?:^|[^A-Za-z0-9_-])(?:` + strings.Join([]string{
	`sk-ant-[A-Za-z0-9_-]{20,}`,
	`sk-(?:proj|svcacct|admin)-[A-Za-z0-9_-]{20,}`,
	`sk-[A-Za-z0-9]{40,}`,
	`gh[pousr]_[A-Za-z0-9]{36,}`,
	`github_pat_[A-Za-z0-9_]{40,}`,
	`glpat-[A-Za-z0-9_-]{20,}`,
	`(?:AKIA|ASIA)[A-Z0-9]{16}(?:[^A-Za-z0-9]|$)`,
	`AIza[A-Za-z0-9_-]{35}`,
	`xox[abprs]-[A-Za-z0-9-]{20,}`,
	`eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}`,
	`-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----`,
}, "|") + `)`)

// keyOverlap is more than any of the forms needs, so that a key at the border of two parts is found.
const keyOverlap = 4 << 10

var stampOfLine = regexp.MustCompile(`"timestamp":\s*"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]{8,16}Z)"`)

// search looks through a session file. hidden are the placeholders of the run, which look like a key and are none. last is the
// newest time that stands in the file.
func search(r io.Reader, hidden []string) (key bool, last time.Time, err error) {
	part := make([]byte, 1<<20)
	kept := 0
	for {
		n, err := io.ReadFull(r, part[kept:])
		text := part[:kept+n]
		look := text
		for _, h := range hidden {
			if h != "" && bytes.Contains(look, []byte(h)) {
				look = bytes.ReplaceAll(look, []byte(h), []byte(" "))
			}
		}
		if keyForms.Match(look) {
			return true, last, nil
		}
		for _, m := range stampOfLine.FindAllSubmatch(text, -1) {
			if at, err := time.Parse(time.RFC3339, string(m[1])); err == nil && at.After(last) {
				last = at
			}
		}
		if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
			return false, last, nil
		}
		if err != nil {
			return false, last, err
		}
		kept = copy(part, text[len(text)-min(len(text), keyOverlap):])
	}
}

// conversation is the agent's own files of a run, on the keeper's volume.
type conversation struct {
	id      string
	spool   *archive.Spool
	entries []link.Entry // below the home folder
	left    int          // how many files were left out
}

// takeSession fetches the session files of the agent, and refuses them all when one holds a key.
func (f *machineFiles) takeSession(ctx context.Context, d *agentdef.Definition, most int64, hidden []string) (_ *conversation, err error) {
	spool, err := archive.NewSpool(f.dir, most)
	if err != nil {
		return nil, err
	}
	s := &conversation{spool: spool}
	defer func() {
		if err != nil {
			_ = spool.Close()
		}
	}()
	for _, folder := range d.Persist {
		below := strings.TrimPrefix(path.Clean(folder), "~/")
		err := files.Get(ctx, f.link, f.id(), link.Get{Path: path.Join(homeFolder, below), MaxBytes: max(spool.Left(), 1)}, files.Take{
			Begin: func(t *link.Tree) error {
				s.left += len(t.Notes)
				for _, e := range t.Entries {
					if slices.Contains(signInNames, strings.ToLower(path.Base(e.Path))) {
						if e.Kind == link.FileEntry {
							s.left++
						}
						continue
					}
					e.Path = path.Join(below, e.Path)
					s.entries = append(s.entries, e)
				}
				return nil
			},
			File: func(e link.Entry, r io.Reader) error {
				if slices.Contains(signInNames, strings.ToLower(path.Base(e.Path))) {
					_, err := io.Copy(io.Discard, r)
					return err
				}
				_, err := spool.Add(path.Join(below, e.Path), r)
				return err
			},
		})
		var said *link.FailedError
		switch {
		case errors.As(err, &said) && said.Code == link.FailedNotFound:
			continue // the agent has not written there
		case errors.As(err, &said) && said.Code == link.FailedTooLarge, errors.Is(err, archive.ErrTooLarge):
			return nil, notKept(fmt.Sprintf("the conversation is larger than %d bytes", most))
		case err != nil:
			return nil, err
		}
	}
	// The names say which files are sessions. Of more than one the agent goes on with the one that was written last.
	var newest time.Time
	for _, e := range s.entries {
		if e.Kind != link.FileEntry {
			continue
		}
		r, err := spool.Open(e.Path)
		if err != nil {
			return nil, err
		}
		found, last, err := search(r, hidden)
		if err != nil {
			return nil, err
		}
		if found {
			return nil, notKept("the conversation holds something that looks like a key")
		}
		if id, is := d.SessionOf("~/" + e.Path); is && (s.id == "" || last.After(newest)) {
			s.id, newest = id, last
		}
	}
	if s.id == "" {
		return nil, notKept("the agent wrote no conversation")
	}
	return s, nil
}

// saveState streams the state of the run to put. Nothing of it is kept unless put saw its end.
func (f *machineFiles) saveState(ctx context.Context, d *agentdef.Definition, most int64, hidden []string, put func(io.Reader) error) (left int, err error) {
	ctx, cancel := context.WithTimeout(ctx, f.limits.Collect)
	defer cancel()
	s, err := f.takeSession(ctx, d, min(mostSession, most/2), hidden)
	if err != nil {
		return 0, err
	}
	defer func() { _ = s.spool.Close() }()
	left = s.left
	entries, names, size := len(s.entries)+stateEntries, int64(stateNames), int64(0)
	count := func(e link.Entry, folder string) {
		names += int64(len(folder) + 1 + len(e.Path) + len(e.Target))
		size += e.Size
	}
	for _, e := range s.entries {
		count(e, stateHome)
	}
	err = f.part(ctx, "state", func(ctx context.Context, w io.Writer) error {
		a := archive.NewWriter(w)
		about, err := json.Marshal(savedAbout{Form: stateForm, Agent: d.ID, Version: d.Install.Version, Session: s.id})
		if err != nil {
			return err
		}
		if err := a.Entry(stateAbout, link.Entry{Kind: link.FileEntry, Size: int64(len(about))}, bytes.NewReader(about)); err != nil {
			return err
		}
		for _, e := range s.entries {
			var r io.Reader
			if e.Kind == link.FileEntry {
				if r, err = s.spool.Open(e.Path); err != nil {
					return err
				}
			}
			if err := a.Entry(path.Join(stateHome, e.Path), e, r); err != nil {
				return err
			}
		}
		p := packer{to: a}
		err = files.Get(ctx, f.link, f.id(), link.Get{Path: DefaultDir, MaxBytes: max(most-size, 1)}, p.take(
			func(e link.Entry) string { return path.Join(stateFiles, e.Path) },
			func(t *link.Tree) error {
				left += len(t.Notes)
				entries += len(t.Entries)
				for _, e := range t.Entries {
					count(e, stateFiles)
				}
				// What does not fit into one list could not be read again.
				if entries > link.MaxFileEntries || names > link.MaxFileNames {
					return notKept("the run has too many files")
				}
				return nil
			}))
		var said *link.FailedError
		if errors.As(err, &said) && said.Code == link.FailedTooLarge {
			return notKept(fmt.Sprintf("the files and the conversation are larger than %d bytes", most))
		}
		if err != nil {
			return err
		}
		return a.Close()
	}, func(_ run.PartName, r io.Reader) error { return put(r) })
	return left, err
}

// cannotResume is the answer to a request that goes on from a state that this run cannot take.
func cannotResume(reason string) error {
	return &run.Error{Code: run.NotOffered, Message: "The run cannot go on from that run: " + reason, Details: map[string]any{"member": "resumes", "reason": reason}}
}

// restoreState puts a saved state into the machine and gives the id of its session.
func (f *machineFiles) restoreState(ctx context.Context, d *agentdef.Definition, most int64, from io.Reader) (session string, _ run.Record, err error) {
	ctx, cancel := context.WithTimeout(ctx, f.limits.Start)
	defer cancel()
	limits := archive.DefaultMost()
	limits.Bytes, limits.Cases = min(limits.Bytes, most), true
	spool, err := archive.NewSpool(f.dir, limits.Bytes)
	if err != nil {
		return "", run.Record{}, err
	}
	defer func() { _ = spool.Close() }()
	tree, err := archive.Unpack(ctx, from, spool, limits)
	if errors.Is(err, archive.ErrTooLarge) {
		return "", run.Record{}, cannotResume("its files are larger than this run has room for.")
	}
	if err != nil {
		return "", run.Record{}, err
	}
	// What stands behind the end of the archive must be right too: the digest is checked with the last byte.
	if _, err := io.Copy(io.Discard, from); err != nil {
		return "", run.Record{}, err
	}
	about, err := aboutOf(spool)
	if err != nil {
		return "", run.Record{}, err
	}
	switch {
	case about.Form != stateForm:
		return "", run.Record{}, cannotResume("its state has a form that this version does not know.")
	case about.Agent != d.ID:
		return "", run.Record{}, cannotResume("its state is that of another agent.")
	case newer(about.Version, d.Install.Version):
		return "", run.Record{}, cannotResume(fmt.Sprintf("its state was written by version %s of the agent, and this place has the older version %s.", short(about.Version), d.Install.Version))
	}
	var n, size int64
	for _, one := range []struct{ part, folder string }{{stateHome, homeFolder}, {stateFiles, DefaultDir}} {
		list := link.NewTree(0)
		for _, e := range tree.Entries {
			below, is := strings.CutPrefix(e.Path, one.part+"/")
			if !is {
				continue
			}
			if one.part == stateHome && !persisted(d, below) {
				return "", run.Record{}, errors.New("keeper: a saved state holds a file that is none of the agent's sessions")
			}
			e.Path = below
			if err := list.Add(e); err != nil {
				return "", run.Record{}, err
			}
		}
		if len(list.Entries) == 0 {
			continue
		}
		err := files.Put(ctx, f.link, f.id(), one.folder, list, func(e link.Entry) (io.ReadCloser, error) {
			s, err := spool.Open(one.part + "/" + e.Path)
			return io.NopCloser(s), err
		})
		if err != nil {
			return "", run.Record{}, fmt.Errorf("keeper: the saved state could not be put into the machine: %w", err)
		}
		n, size = n+count(list), size+list.Bytes
	}
	return about.Session, moved("state", "The run goes on from a saved state", map[string]any{"files": n, "bytes": size}), nil
}

func aboutOf(spool *archive.Spool) (out savedAbout, err error) {
	r, err := spool.Open(stateAbout)
	if err != nil {
		return out, errors.New("keeper: a saved state does not say whose it is")
	}
	b, err := io.ReadAll(io.LimitReader(r, mostAbout+1))
	if err == nil && len(b) > mostAbout {
		err = errors.New("it is too long")
	}
	if err == nil {
		err = json.Unmarshal(b, &out)
	}
	if err != nil {
		return out, fmt.Errorf("keeper: a saved state cannot be read: %w", err)
	}
	return out, nil
}

// persisted says whether a path below the home folder, or a folder above it, belongs to the session files of the agent.
func persisted(d *agentdef.Definition, p string) bool {
	return slices.ContainsFunc(d.Persist, func(folder string) bool {
		folder = strings.TrimPrefix(path.Clean(folder), "~/")
		return p == folder || strings.HasPrefix(p, folder+"/") || strings.HasPrefix(folder, p+"/")
	})
}

// newer compares two versions by their numbers. What is no number counts as 0, and a longer one is newer than its start.
func newer(a, b string) bool {
	numbers := func(text string) []int {
		var out []int
		for _, part := range strings.FieldsFunc(text, func(r rune) bool { return r == '.' || r == '-' || r == '+' }) {
			n, _ := strconv.Atoi(part)
			out = append(out, n)
		}
		return out
	}
	return slices.Compare(numbers(a), numbers(b)) > 0
}

// saver keeps the state of a run at its end, and takes that of the run before.
type saver struct {
	agent  *agent
	files  *machineFiles
	core   Core
	most   int64
	hidden func() map[string]string
	// settled waits until the core has the result, which goes first when there is little room.
	settled func(context.Context) error
	record  func(context.Context, run.Record) error
	resumes string
}

// keep implements run.Config.Keep. A state that is not kept is told in the log and spoils nothing of the run.
func (s *saver) keep(ctx context.Context, why run.Cause) error {
	var left int
	var err error
	switch why {
	case run.MachineLost:
		err = notKept("the machine was lost")
	case run.KeeperLost:
		err = notKept("the keeper was told to end")
	default:
		left, err = s.save(ctx)
	}
	if err == nil && left == 0 {
		return nil // the core writes the record of what it keeps
	}
	r := run.Record{Kind: "system", Outcome: "error", Attrs: map[string]any{"act": "move", "direction": "out", "via": "state", "path": DefaultDir}}
	if err != nil {
		r.Summary = "No state of this run was kept, so no run can go on from it"
		r.Attrs["reason"] = whyNoState(err)
	} else {
		r.Summary = "The saved state leaves out files that can hold a sign-in or that the machine could not take"
		r.Attrs["unreadCount"] = left
	}
	return s.record(ctx, r)
}

func (s *saver) save(ctx context.Context) (int, error) {
	if err := s.settled(ctx); err != nil {
		return 0, err
	}
	hidden := []string{}
	if s.hidden != nil {
		for _, v := range s.hidden() {
			hidden = append(hidden, v)
		}
	}
	slices.SortFunc(hidden, func(a, b string) int { return cmp.Compare(len(b), len(a)) })
	return s.files.saveState(ctx, s.agent.definition, s.most, hidden, func(r io.Reader) error {
		_, err := putFile(ctx, s.core, intake.FileState, intake.StateName, r, func() {})
		return err
	})
}

// whyNoState is for people. What a guest says in its own words stays out of it.
func whyNoState(err error) string {
	var no notKept
	var said *link.FailedError
	var f *intake.Fault
	switch {
	case errors.As(err, &no):
		return string(no)
	case errors.As(err, &said) && said.Code == link.FailedChanged:
		return "the files changed while they were read"
	case errors.As(err, &said):
		return "the machine did not give its files"
	case errors.As(err, &f):
		return "the core did not take it: " + f.Message
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, context.Canceled):
		return "the time for it was over"
	}
	return "it did not come through"
}

// restore implements run.Config.Restore.
func (s *saver) restore(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	still := time.AfterFunc(fileWait, cancel)
	defer still.Stop()
	from, err := s.core.OpenFile(ctx, intake.FileState, intake.StateName)
	if intake.IsCode(err, intake.CodeNotFound) {
		return cannotResume("there is no saved state of it for you. It may not have ended, its time may be over, or it kept none.")
	}
	if err != nil {
		return err
	}
	defer func() { _ = from.Close() }()
	id, said, err := s.files.restoreState(ctx, s.agent.definition, s.most, reads{from, func() { still.Reset(fileWait) }})
	if err != nil {
		return err
	}
	s.agent.choices.Session = id
	said.Attrs["resumes"] = s.resumes
	return s.record(ctx, said)
}
