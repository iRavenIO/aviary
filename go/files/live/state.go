package live

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// What is in the state folder, which is on the Mac and outside of the project.
const (
	baseFile   = "base.jsonl"   // what both sides had in common last
	sentFile   = "sent.jsonl"   // what went to the run, and nobody knows yet whether it came
	takenFile  = "taken.jsonl"  // what the run changed in the folder of the person
	statusFile = "status.json"  // for the person
	choicesDir = "choices"      // what the person decided, until it is read
	beforeDir  = "before"       // what was in the place of each thing that the run changed
	theirsDir  = "from-the-run" // the version of the run, where both changed the same file
)

// The sides of a choice.
const (
	TakeMac = "mac"
	TakeRun = "run"
)

// Status is what a person may want to know of a live copy.
type Status struct {
	// At is when both sides were compared last, and Equal when they were the same last.
	At    time.Time `json:"at"`
	Equal time.Time `json:"equal,omitzero"`
	Files int       `json:"files"`
	Took  int       `json:"took"` // things taken from the run
	Gave  int       `json:"gave"`
	// Conflicts are the paths that both sides changed. Each waits for a choice.
	Conflicts []string `json:"conflicts,omitempty"`
	// RunDeletes are deletions of the run that wait for a yes, and MacDeletes those of the Mac.
	RunDeletes []string `json:"run_deletes,omitempty"`
	MacDeletes []string `json:"mac_deletes,omitempty"`
	// Left says of a path why it stays on its side.
	Left map[string]string `json:"left,omitempty"`
	Done bool              `json:"done,omitempty"`
}

// Waiting says whether something waits for the person.
func (s Status) Waiting() bool {
	return len(s.Conflicts)+len(s.RunDeletes)+len(s.MacDeletes) > 0
}

// ReadStatus reads the status from a state folder.
func ReadStatus(state string) (Status, error) {
	var s Status
	b, err := os.ReadFile(filepath.Join(state, statusFile)) //nolint:gosec // the caller names it
	if err != nil {
		return s, err
	}
	return s, json.Unmarshal(b, &s)
}

type choice struct {
	Take  string   `json:"take"`
	Paths []string `json:"paths"`
}

// Choose says which side is right about these paths. Without a path it is about all that wait.
func Choose(state, take string, paths []string) error {
	if take != TakeMac && take != TakeRun {
		return errors.New("live: a choice is mac or run")
	}
	dir := filepath.Join(state, choicesDir)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return writeJSON(filepath.Join(dir, rand.Text()+".json"), choice{Take: take, Paths: paths})
}

// choices takes what the person decided since the last time.
func choices(state string) []choice {
	dir := filepath.Join(state, choicesDir)
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var all []choice
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		name := filepath.Join(dir, e.Name())
		var c choice
		if b, err := os.ReadFile(name); err == nil && json.Unmarshal(b, &c) == nil { //nolint:gosec // it is in our folder
			all = append(all, c)
		}
		_ = os.Remove(name)
	}
	return all
}

func writeJSON(name string, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	if err := os.WriteFile(name+".new", b, 0o600); err != nil {
		return err
	}
	return os.Rename(name+".new", name)
}

// journal is a list of entries on the disk, of which each change is a line.
type journal struct {
	all  map[string]*Entry
	file *os.File
	w    *bufio.Writer
}

type journalLine struct {
	Path  string `json:"path"`
	Entry *Entry `json:"entry"`
	// Out: the path is not in the list. Without it an empty entry says that nothing is at the path.
	Out bool `json:"out,omitempty"`
}

func readJournal(name string) (map[string]*Entry, error) {
	all := map[string]*Entry{}
	f, err := os.Open(name) //nolint:gosec // it is in our folder
	if errors.Is(err, fs.ErrNotExist) {
		return all, nil
	}
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	lines := json.NewDecoder(bufio.NewReader(f))
	for {
		var l journalLine
		if lines.Decode(&l) != nil {
			return all, nil // the end, or a last line that was not written whole
		}
		if l.Out {
			delete(all, l.Path)
		} else {
			all[l.Path] = l.Entry
		}
	}
}

// openJournal reads the list and writes it anew, without what is out of date.
func openJournal(name string) (*journal, error) {
	all, err := readJournal(name)
	if err != nil {
		return nil, err
	}
	f, err := os.OpenFile(name+".new", os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600) //nolint:gosec // it is in our folder
	if err != nil {
		return nil, err
	}
	j := &journal{all: all, file: f, w: bufio.NewWriter(f)}
	for p, e := range all {
		j.write(journalLine{Path: p, Entry: e})
	}
	if err := errors.Join(j.flush(), os.Rename(name+".new", name)); err != nil {
		_ = f.Close()
		return nil, err
	}
	return j, nil
}

func (j *journal) write(l journalLine) {
	b, _ := json.Marshal(l) //nolint:errchkjson // it is made of text and numbers
	_, _ = j.w.Write(append(b, '\n'))
}

func (j *journal) set(p string, e *Entry) {
	j.all[p] = e
	j.write(journalLine{Path: p, Entry: e})
}

func (j *journal) drop(p string) {
	if _, is := j.all[p]; is {
		delete(j.all, p)
		j.write(journalLine{Path: p, Out: true})
	}
}

func (j *journal) flush() error { return j.w.Flush() }

func (j *journal) close() error { return errors.Join(j.flush(), j.file.Close()) }

func sorted(all map[string]bool) []string {
	list := make([]string, 0, len(all))
	for p := range all {
		list = append(list, p)
	}
	slices.Sort(list)
	return list
}
