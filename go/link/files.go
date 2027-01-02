package link

import (
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"
)

// This file is the content of a FilesChannel stream: what the keeper asks, and the form in which files go
// either way. The text of it is section 9 of SPEC.md.
//
// Files go as Entries, then Data, then End. FilesWriter and FilesReader keep that order and all limits.

// The limits of one transfer. A Put, a Get or a Result can ask for less.
const (
	MaxFileEntries = 1 << 18  // entries and notes together
	MaxFileNames   = 32 << 20 // bytes of all paths, targets and reasons
	MaxFileBytes   = 8 << 30  // bytes of all files
	MaxFileDepth   = 128      // parts of one path
	maxFilePath    = 4096
	maxFilePart    = 255
)

// The kinds of an Entry.
const (
	FileEntry    = "file"
	FolderEntry  = "folder"
	LinkEntry    = "link"
	DeletedEntry = "deleted" // in a Result only: it was in the base and is not there any more
)

// Entry is one thing in a tree.
type Entry struct {
	// Path is relative to the tree, in UTF-8, with "/" between its parts. No part is empty, "." or "..".
	Path string `json:"path"`
	Kind string `json:"kind"`
	// Executable and Size are for a file only.
	Executable bool  `json:"executable"`
	Size       int64 `json:"size"`
	// Target is for a link only. It is relative, and ".." stands only at its start and never leaves the tree.
	Target string `json:"target"`
}

// Note names a path that is not in the tree, or that a reader should look at, and why.
type Note struct {
	// Path is quoted as Go does where it is not plain text.
	Path   string `json:"path"`
	Reason string `json:"reason"`
}

// Put writes the files that follow it below the folder Path. What is there and has another path stays.
type Put struct {
	Path string `json:"path"`
}

// Get asks for the file or the folder Path.
type Get struct {
	Path string `json:"path"`
	// WithoutGit leaves out everything that is named ".git".
	WithoutGit bool `json:"without_git"`
	// MaxBytes is how much the files may have together. 0 is MaxFileBytes.
	MaxBytes int64 `json:"max_bytes"`
}

// Clone fetches one commit into the folder Path, which is empty or not there. Only before the first Start.
type Clone struct {
	Path string `json:"path"`
	// URL is https, without a user, a query or a fragment.
	URL string `json:"url"`
	// Ref is a branch or a tag, Commit a full hash. With both, Ref must be that commit. With none it is
	// the default branch.
	Ref    string `json:"ref"`
	Commit string `json:"commit"`
	// Depth is how many commits of the history come. 0 is all.
	Depth int `json:"depth"`
	// Exclude are patterns beside the built-in ones. A file that matches is there and is named in the answer.
	Exclude []string `json:"exclude"`
}

// Base keeps what the folder Path holds now as what a Result compares with. Once, and only before the first Start.
type Base struct {
	Path string `json:"path"`
}

// The phases of a Live.
const (
	LiveFirst = "first" // before the first Start: the program waits for the files
	LiveRun   = "run"   // beside the program
	LiveLast  = "last"  // after the end of the program
)

// Live keeps the folder Path the same as one on the Mac of the person. After this message the stream carries bytes of another
// protocol in both directions, go/files/live, whose side in the run the guest serves. The guest ends its side when that
// protocol came to its end, and resets the stream when it did not.
type Live struct {
	Path  string `json:"path"`
	Phase string `json:"phase"`
}

// The forms of a Result.
const (
	ChangesForm = "changes" // the files that are new or differ, and the deleted ones
	PatchForm   = "patch"   // one file PatchName, for "git apply"
)

// PatchName is the path of the one file of a PatchForm.
const PatchName = "result.patch"

// Result asks what changed since the Base.
type Result struct {
	Form string `json:"form"`
	// MaxBytes is how much the changed files or the patch may have. 0 is MaxFileBytes.
	MaxBytes int64 `json:"max_bytes"`
}

// Done says that a Put or a Base is complete.
type Done struct{}

// Cloned says that a Clone is complete. Entries with nothing but Notes came before it: the files that match
// an exclude pattern.
type Cloned struct {
	Commit string `json:"commit"`
	// Excluded is how many files match. NoList says that they were too many to be named.
	Excluded int  `json:"excluded"`
	NoList   bool `json:"no_list"`
}

// The codes of Failed.
const (
	FailedRefused  = "refused"   // the request, or what came with it, is not allowed
	FailedNotFound = "not_found" // there is no such path
	FailedTooLarge = "too_large" // a limit
	FailedChanged  = "changed"   // a file changed while it was read
	FailedOther    = "failed"
)

// Failed ends a transfer in place of its answer. A Put then changed nothing, unless it says so.
type Failed struct {
	Code  string `json:"code"`
	Error string `json:"error"`
}

// Entries is a part of the list of a tree. A parent stands before what is in it, if it stands there at all.
type Entries struct {
	Entries []Entry `json:"entries"`
	Notes   []Note  `json:"notes"`
}

// Data is a part of the bytes of the files, one after another in the order of their entries. The message
// holds the bytes themselves and no JSON.
type Data struct{ Bytes []byte }

// End is the end of the files.
type End struct {
	// Digest is the SHA-384 of the bytes of all files, in 96 hex digits.
	Digest string `json:"digest"`
}

func (Put) kind() kind     { return kindPut }
func (Get) kind() kind     { return kindGet }
func (Clone) kind() kind   { return kindClone }
func (Base) kind() kind    { return kindBase }
func (Result) kind() kind  { return kindResult }
func (Live) kind() kind    { return kindLive }
func (Done) kind() kind    { return kindDone }
func (Cloned) kind() kind  { return kindCloned }
func (Failed) kind() kind  { return kindFailed }
func (Entries) kind() kind { return kindEntries }
func (Data) kind() kind    { return kindData }
func (End) kind() kind     { return kindEnd }

func badText(s string) bool { return strings.ContainsRune(s, 0) || !utf8.ValidString(s) }

// validFolder says whether s is an absolute path without "..".
func validFolder(s string) bool {
	return strings.HasPrefix(s, "/") && len(s) <= maxFilePath && !badText(s) && !slices.Contains(strings.Split(s, "/"), "..")
}

// ValidPath says whether s can be the path of an Entry.
func ValidPath(s string) bool {
	if s == "" || len(s) > maxFilePath || badText(s) {
		return false
	}
	parts := strings.Split(s, "/")
	return len(parts) <= MaxFileDepth && !slices.ContainsFunc(parts, func(p string) bool {
		return p == "" || p == "." || p == ".." || len(p) > maxFilePart
	})
}

// ValidTarget says whether the link at path may point to target. A target such as "a/../b" is refused although
// it may stay inside: with a as another link nobody can tell. With ".." only at the start, a link cannot
// leave the tree, whatever other links are there.
func ValidTarget(path, target string) bool {
	if target == "" || len(target) > maxFilePath || badText(target) || strings.HasPrefix(target, "/") {
		return false
	}
	up, names := 0, false
	for _, p := range strings.Split(target, "/") {
		switch {
		case p == "" || p == ".":
		case p != "..":
			names = true
		case names:
			return false
		default:
			up++
		}
	}
	return up <= strings.Count(path, "/")
}

func (e Entry) check() error {
	if !ValidPath(e.Path) {
		return refused("the path of an entry")
	}
	file, link := e.Kind == FileEntry, e.Kind == LinkEntry
	switch {
	case !file && !link && e.Kind != FolderEntry && e.Kind != DeletedEntry:
		return refused("the kind of an entry")
	case e.Size < 0 || e.Size > MaxFileBytes || !file && (e.Size != 0 || e.Executable):
		return refused("the size of an entry")
	case link && !ValidTarget(e.Path, e.Target) || !link && e.Target != "":
		return refused("the target of a link")
	}
	return nil
}

func validLimit(n int64) bool { return n >= 0 && n <= MaxFileBytes }

func (m Put) check() error { return must(validFolder(m.Path), "the folder of a put") }

func (m Get) check() error { return must(validFolder(m.Path) && validLimit(m.MaxBytes), "a get") }

var (
	urlForm    = regexp.MustCompile(`^https://[A-Za-z0-9.\-\[\]:]+/[!-~]+$`)
	refForm    = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._/-]{0,254}$`)
	commitForm = regexp.MustCompile(`^([0-9a-f]{40}|[0-9a-f]{64})$`)
	digestForm = regexp.MustCompile(`^[0-9a-f]{96}$`)
)

func (m Clone) check() error {
	bad := func(s string) bool { return s == "" || len(s) > 1024 || badText(s) }
	switch {
	case !validFolder(m.Path):
		return refused("the folder of a clone")
	case len(m.URL) > 2048 || !urlForm.MatchString(m.URL) || strings.ContainsAny(m.URL, `@?#\`):
		return refused("the address of a clone") // without its text: a caller can put a secret there
	case m.Ref != "" && (!refForm.MatchString(m.Ref) || strings.Contains(m.Ref, "..") || strings.Contains(m.Ref, "//") ||
		strings.HasSuffix(m.Ref, "/") || strings.HasSuffix(m.Ref, ".lock") || strings.HasSuffix(m.Ref, ".")):
		return refused("the ref of a clone")
	case m.Commit != "" && !commitForm.MatchString(m.Commit):
		return refused("the commit of a clone")
	case m.Depth < 0 || m.Depth > 1<<30:
		return refused("the depth of a clone")
	case len(m.Exclude) > 1024 || slices.ContainsFunc(m.Exclude, bad):
		return refused("the exclude patterns")
	}
	return nil
}

func (m Base) check() error {
	return must(validFolder(m.Path) && m.Path != "/", "the folder of a base")
}

func (m Live) check() error {
	return must(validFolder(m.Path) && m.Path != "/" && slices.Contains([]string{LiveFirst, LiveRun, LiveLast}, m.Phase), "a live folder")
}

func (m Result) check() error {
	return must((m.Form == ChangesForm || m.Form == PatchForm) && validLimit(m.MaxBytes), "a result")
}

func (Done) check() error { return nil }

func (m Cloned) check() error {
	return must(commitForm.MatchString(m.Commit) && m.Excluded >= 0 && (!m.NoList || m.Excluded > 0), "cloned")
}

func (m Failed) check() error {
	ok := slices.Contains([]string{FailedRefused, FailedNotFound, FailedTooLarge, FailedChanged, FailedOther}, m.Code)
	return must(ok && len(m.Error) <= maxText, "failed")
}

func (m Entries) check() error {
	for _, e := range m.Entries {
		if err := e.check(); err != nil {
			return err
		}
	}
	for _, n := range m.Notes {
		if n.Path == "" || len(n.Path) > 4*maxFilePath+2 || len(n.Reason) > 256 {
			return refused("a note")
		}
	}
	return nil
}

func (m Data) check() error { return must(len(m.Bytes) > 0, "empty data") }

func (m End) check() error { return must(digestForm.MatchString(m.Digest), "the digest") }

// ErrTooLarge says that a tree is above a limit.
var ErrTooLarge = errors.New("link: the files are above a limit")

// Tree is the list of a transfer, checked as a whole.
type Tree struct {
	Entries []Entry
	Notes   []Note
	Bytes   int64 // of all files

	names    int
	maxBytes int64
	is       map[string]string // the kind of every path, also of the folders that only a longer path names
	gone     map[string]struct{}
}

// NewTree makes an empty list for at most maxBytes of files. 0 is MaxFileBytes.
func NewTree(maxBytes int64) *Tree {
	if maxBytes <= 0 || maxBytes > MaxFileBytes {
		maxBytes = MaxFileBytes
	}
	return &Tree{maxBytes: maxBytes, is: map[string]string{}, gone: map[string]struct{}{}}
}

func (t *Tree) grow(n int) error {
	t.names += n
	if len(t.Entries)+len(t.Notes) >= MaxFileEntries || t.names > MaxFileNames {
		return ErrTooLarge
	}
	return nil
}

// Add puts e at the end of the list. It refuses a path that is there already, and one below a file or a link:
// what is written there would go where the link points.
func (t *Tree) Add(e Entry) error {
	if err := e.check(); err != nil {
		return err
	}
	if err := t.grow(len(e.Path) + len(e.Target)); err != nil {
		return err
	}
	_, gone := t.gone[e.Path]
	if e.Kind == DeletedEntry {
		if _, there := t.is[e.Path]; there || gone {
			return refused("a path that is there twice")
		}
		t.gone[e.Path] = struct{}{}
		t.Entries = append(t.Entries, e)
		return nil
	}
	if _, there := t.is[e.Path]; there || gone {
		return refused("a path that is there twice")
	}
	for i := len(e.Path) - 1; i > 0; i-- {
		if e.Path[i] != '/' {
			continue
		}
		parent := e.Path[:i]
		if k, there := t.is[parent]; there {
			if k != FolderEntry {
				return refused("a path below a file or a link")
			}
			break // its own parents were looked at then
		}
		if _, gone := t.gone[parent]; gone {
			return refused("a path below a deleted one")
		}
		t.is[parent] = FolderEntry
		// A folder that no entry names costs memory too.
		if t.names += len(parent); t.names > MaxFileNames {
			return ErrTooLarge
		}
	}
	if e.Size > t.maxBytes-t.Bytes {
		return ErrTooLarge
	}
	t.is[e.Path] = e.Kind
	t.Bytes += e.Size
	t.Entries = append(t.Entries, e)
	return nil
}

// Note adds a note. A path that is not plain text is quoted, and a long one is cut.
func (t *Tree) Note(path, reason string) error {
	n := NewNote(path, reason)
	if err := t.addNote(n); err != nil {
		return err
	}
	return nil
}

// NewNote makes a note of any path.
func NewNote(path, reason string) Note {
	if !utf8.ValidString(path) || strings.ContainsFunc(path, func(r rune) bool { return r < ' ' || r == 0x7f }) || path == "" {
		path = fmt.Sprintf("%+q", path)
	}
	if len(path) > maxFilePath {
		path = strings.ToValidUTF8(path[:maxFilePath], "")
	}
	return Note{path, reason}
}

func (t *Tree) addNote(n Note) error {
	if err := t.grow(len(n.Path) + len(n.Reason)); err != nil {
		return err
	}
	t.Notes = append(t.Notes, n)
	return nil
}

// SendList sends the list of t. The bytes of its files follow with a FilesWriter.
func (t *Tree) SendList(w io.Writer) error {
	return sendList(w, t.Entries, t.Notes)
}

func sendList(w io.Writer, entries []Entry, notes []Note) error {
	// JSON makes a byte at most six, and the names of the members add less than 128.
	const most = MaxFilesMessage/6 - 1024
	var part Entries
	size := 0
	flush := func() error {
		err := WriteMessage(w, part)
		part, size = Entries{}, 0
		return err
	}
	room := func(n int) error {
		if size += n + 128; size > most && len(part.Entries)+len(part.Notes) > 0 {
			err := flush()
			size = n + 128
			return err
		}
		return nil
	}
	for _, e := range entries {
		if err := room(len(e.Path) + len(e.Target)); err != nil {
			return err
		}
		part.Entries = append(part.Entries, e)
	}
	for _, n := range notes {
		if err := room(len(n.Path) + len(n.Reason)); err != nil {
			return err
		}
		part.Notes = append(part.Notes, n)
	}
	if len(part.Entries)+len(part.Notes) > 0 {
		return flush()
	}
	return nil
}

// ErrChanged says that a file had not the size that the list gave it.
var ErrChanged = errors.New("link: a file changed while it was read")

// SendFiles sends t and its files, up to End. open gives the content of a file of the list.
func SendFiles(w io.Writer, t *Tree, open func(Entry) (io.ReadCloser, error)) error {
	if err := t.SendList(w); err != nil {
		return err
	}
	digest := sha512.New384()
	buf := make([]byte, 128<<10)
	for _, e := range t.Entries {
		if e.Kind != FileEntry {
			continue
		}
		if err := sendFile(io.MultiWriter(digest, dataWriter{w}), e, open, buf); err != nil {
			return err
		}
	}
	return WriteMessage(w, End{hex.EncodeToString(digest.Sum(nil))})
}

// dataWriter sends each Write as one Data. Its writes are never longer than the buffer of SendFiles.
type dataWriter struct{ w io.Writer }

func (d dataWriter) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	return len(p), WriteMessage(d.w, Data{p})
}

func sendFile(w io.Writer, e Entry, open func(Entry) (io.ReadCloser, error), buf []byte) error {
	f, err := open(e)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	for left := e.Size; ; {
		n, err := f.Read(buf)
		if int64(n) > left || errors.Is(err, io.EOF) && int64(n) != left {
			return ErrChanged
		}
		if _, werr := w.Write(buf[:n]); werr != nil {
			return werr
		}
		left -= int64(n)
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

// FailedError is a Failed that came in place of files.
type FailedError struct{ Failed }

func (e *FailedError) Error() string { return "link: the guest could not do it: " + e.Code }

// ReadFiles reads one transfer. begin gets the whole list before any byte of a file, and may refuse it. file
// gets each file in the order of the list, and reads it to its end or not. Nothing of it counts until ReadFiles
// returned nil: only then the digest was right and the End came.
//
// An error that is ErrChannel says that the peer broke the protocol. A *FailedError is what the guest said.
func ReadFiles(r io.Reader, from Side, maxBytes int64, begin func(*Tree) error, file func(Entry, io.Reader) error) error {
	t := NewTree(maxBytes)
	var m Message
	var err error
	for {
		if m, err = nextFiles(r, from); err != nil {
			return err
		}
		part, ok := m.(Entries)
		if !ok {
			break
		}
		if len(part.Entries)+len(part.Notes) == 0 {
			return refused("an empty list")
		}
		for _, e := range part.Entries {
			if err := t.Add(e); err != nil {
				return err
			}
		}
		for _, n := range part.Notes {
			if err := t.addNote(n); err != nil {
				return err
			}
		}
	}
	if err := begin(t); err != nil {
		return err
	}
	d := &dataReader{r: r, from: from, next: m, digest: sha512.New384()}
	for _, e := range t.Entries {
		if e.Kind != FileEntry {
			continue
		}
		one := &io.LimitedReader{R: d, N: e.Size}
		if err := file(e, one); err != nil {
			return errors.Join(err, d.err)
		}
		if _, err := io.Copy(io.Discard, one); err != nil {
			return err
		}
		if one.N > 0 {
			return refused("fewer bytes than the list says")
		}
	}
	return d.end()
}

func nextFiles(r io.Reader, from Side) (Message, error) {
	m, err := ReadMessage(r, FilesChannel, from)
	if errors.Is(err, io.EOF) {
		return nil, refused("files without an end")
	}
	if err != nil {
		return nil, err
	}
	switch m := m.(type) {
	case Entries, Data, End:
		return m, nil
	case Failed:
		return nil, &FailedError{m}
	}
	return nil, refused("a %T between files", m)
}

// dataReader gives the bytes of all files as one row. io.EOF is the End message.
type dataReader struct {
	r      io.Reader
	from   Side
	next   Message // read already and not used
	left   []byte
	digest hash.Hash
	err    error
	last   *End
}

func (d *dataReader) Read(p []byte) (int, error) {
	for len(d.left) == 0 {
		if d.err != nil {
			return 0, d.err
		}
		m := d.next
		if d.next = nil; m == nil {
			if m, d.err = nextFiles(d.r, d.from); d.err != nil {
				return 0, d.err
			}
		}
		switch m := m.(type) {
		case Data:
			d.left = m.Bytes
			_, _ = d.digest.Write(m.Bytes)
		case End:
			d.last, d.err = &m, io.EOF
		default:
			d.err = refused("a list after the bytes")
		}
	}
	n := copy(p, d.left)
	d.left = d.left[n:]
	return n, nil
}

func (d *dataReader) end() error {
	var one [1]byte
	if n, err := d.Read(one[:]); n > 0 {
		return refused("more bytes than the list says")
	} else if d.last == nil {
		return err
	}
	if hex.EncodeToString(d.digest.Sum(nil)) != d.last.Digest {
		return refused("bytes with another digest")
	}
	return nil
}
