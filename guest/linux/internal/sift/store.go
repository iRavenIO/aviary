package sift

import (
	"bytes"
	"compress/gzip"
	"crypto/rand"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// The store keeps the full output of a command whose shortened text left lines out. It lives in the home of the agent's user and belongs to that user: it is a convenience
// for the agent, not a record of Aviary. Every open is O_NOFOLLOW and relative to the folder's
// own descriptor, so a link put in the place of the folder or of an entry is never followed.
const (
	// EntryBytes is the largest output stored whole. A larger one keeps its first and last
	// EntryHalf bytes with a line between them that says so.
	EntryBytes = 10 << 20
	EntryHalf  = 5 << 20
	// MaxEntries is how many entries the store holds; the oldest go first.
	MaxEntries = 200
	// IDLength is the length of an id: 8 base32 characters, 40 random bits.
	IDLength = 8
	// tempPrefix starts the name of an entry being written. It holds a dot, which no id does.
	tempPrefix = ".tmp-"
	// spoolPrefix starts the name of a spool file of `aviary-sift run`.
	spoolPrefix = ".spool-"
	// tempAge is the age after which a temp file left by a hook that died is removed.
	tempAge = time.Hour
)

// idAlphabet is the alphabet of an id: lower-case base32 (RFC 4648 letters, lower case).
const idAlphabet = "abcdefghijklmnopqrstuvwxyz234567"

var (
	// ErrBadID is returned for an id outside the alphabet or of the wrong length.
	ErrBadID = errors.New("not a valid id")
	// ErrNotFound is returned when no entry has the id.
	ErrNotFound = errors.New("no stored output with this id")
	// ErrCorrupt is returned for an entry that cannot be read back.
	ErrCorrupt = errors.New("the stored output cannot be read")
	// ErrUnsafe is returned when the folder or an entry is a link, not a folder or file, or
	// belongs to another user.
	ErrUnsafe = errors.New("the store is not safe to use")
)

// Store is the folder of stored outputs.
type Store struct {
	Dir string
	// Now gives the time written as an entry's modification time; the oldest entry goes first.
	Now func() time.Time
	// Rand gives the random bytes of ids and temp names.
	Rand io.Reader
	// Limits; zero means the defaults above. Tests make them small.
	EntryBytes int
	MaxEntries int
}

// DefaultDir is the store of the user running this process: ~/.cache/aviary-sift.
func DefaultDir() string {
	home, err := os.UserHomeDir()
	if err != nil || !filepath.IsAbs(home) {
		return ""
	}
	return filepath.Join(home, ".cache", "aviary-sift")
}

// NewStore returns the store at dir with the default limits.
func NewStore(dir string) *Store {
	return &Store{Dir: dir, Now: time.Now, Rand: rand.Reader}
}

// RecallLine is the last line of a shortened text.
func RecallLine(left int, id string) string {
	if left == 0 { // text was rewritten or cut inside a line: no whole line is missing
		return "[Aviary shortened this output. Full output: aviary-sift recall " + id + "]"
	}
	return "[Aviary sifted this output: " + strconv.Itoa(left) + " lines left out. Full output: aviary-sift recall " + id + "]"
}

// RecallLineBytes is the length of a recall line for a count of left lines (with no line break).
// A rule's saving is measured with it counted in.
func RecallLineBytes(left int) int { return len(RecallLine(left, "xxxxxxxx")) }

// ValidID tells whether id is IDLength characters of the id alphabet. An id is checked with it
// before it becomes part of a path.
func ValidID(id string) bool {
	if len(id) != IDLength {
		return false
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		ok := c >= 'a' && c <= 'z' || c >= '2' && c <= '7'
		if !ok {
			return false
		}
	}
	return true
}

func (s *Store) entryBytes() int {
	if s.EntryBytes > 0 {
		return s.EntryBytes
	}
	return EntryBytes
}

// Limit is the largest text the store keeps whole.
func (s *Store) Limit() int { return s.entryBytes() }

func (s *Store) maxEntries() int {
	if s.MaxEntries > 0 {
		return s.MaxEntries
	}
	return MaxEntries
}

func (s *Store) now() time.Time {
	if s.Now != nil {
		return s.Now()
	}
	return time.Now()
}

func (s *Store) random(n int) (string, error) {
	r := s.Rand
	if r == nil {
		r = rand.Reader
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return "", err
	}
	out := make([]byte, n)
	for i, v := range b {
		out[i] = idAlphabet[v&31]
	}
	return string(out), nil
}

// openDir opens the store's folder without following a link and checks that it is a folder of
// this user. With create it makes the folder (0700) and its parent when they are missing, and
// narrows a folder of this user to 0700.
func (s *Store) openDir(create bool) (int, error) {
	if s.Dir == "" || !filepath.IsAbs(s.Dir) {
		return -1, ErrUnsafe
	}
	if create {
		if err := os.MkdirAll(filepath.Dir(s.Dir), 0o700); err != nil {
			return -1, err
		}
		if err := unix.Mkdir(s.Dir, 0o700); err != nil && !errors.Is(err, unix.EEXIST) {
			return -1, err
		}
	}
	fd, err := unix.Open(s.Dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return -1, ErrNotFound
		}
		// ELOOP (a link) and ENOTDIR (a file) end here.
		return -1, ErrUnsafe
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || st.Mode&unix.S_IFMT != unix.S_IFDIR || int(st.Uid) != os.Geteuid() {
		_ = unix.Close(fd)
		return -1, ErrUnsafe
	}
	if create && st.Mode&0o777 != 0o700 {
		if err := unix.Fchmod(fd, 0o700); err != nil {
			_ = unix.Close(fd)
			return -1, ErrUnsafe
		}
	}
	return fd, nil
}

// limit keeps text whole when it fits the entry limit, else its first and last half with a line
// between them. It returns true when it left bytes out.
func (s *Store) limit(text string) (string, bool) {
	max := s.entryBytes()
	if len(text) <= max {
		return text, false
	}
	half := max / 2
	head := half
	for head > 0 && !utf8.RuneStart(text[head]) {
		head--
	}
	tail := len(text) - half
	for tail < len(text) && !utf8.RuneStart(text[tail]) {
		tail++
	}
	line := "\n[Aviary stored the first and last " + sizeText(half) + " of this output: " +
		strconv.Itoa(tail-head) + " bytes in the middle were not kept]\n"
	return text[:head] + line + text[tail:], true
}

func sizeText(n int) string {
	if n%(1<<20) == 0 {
		return strconv.Itoa(n>>20) + " MiB"
	}
	return strconv.Itoa(n) + " bytes"
}

// Put stores text and returns its id, and true when the entry holds only the first and last part
// of text. Two hooks may call it at once: each writes its own temp file and renames it to a fresh
// id, and pruning ignores an entry another hook removed first.
func (s *Store) Put(text string) (id string, cut bool, err error) {
	fd, err := s.openDir(true)
	if err != nil {
		return "", false, err
	}
	defer func() { _ = unix.Close(fd) }()
	body, cut := s.limit(text)
	var buf bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&buf, gzip.BestSpeed)
	if _, err := io.WriteString(zw, body); err != nil {
		return "", false, err
	}
	if err := zw.Close(); err != nil {
		return "", false, err
	}
	suffix, err := s.random(16)
	if err != nil {
		return "", false, err
	}
	tmp := tempPrefix + suffix
	tfd, err := unix.Openat(fd, tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return "", false, err
	}
	f := os.NewFile(uintptr(tfd), tmp)
	_, werr := f.Write(buf.Bytes())
	stamp := unix.NsecToTimeval(s.now().UnixNano())
	terr := unix.Futimes(tfd, []unix.Timeval{stamp, stamp})
	cerr := f.Close()
	if err := errors.Join(werr, terr, cerr); err != nil {
		_ = unix.Unlinkat(fd, tmp, 0)
		return "", false, err
	}
	for range 8 {
		cand, err := s.random(IDLength)
		if err != nil {
			break
		}
		var st unix.Stat_t
		if err := unix.Fstatat(fd, cand, &st, unix.AT_SYMLINK_NOFOLLOW); err == nil || !errors.Is(err, unix.ENOENT) {
			continue
		}
		if err := unix.Renameat(fd, tmp, fd, cand); err != nil {
			break
		}
		id = cand
		break
	}
	if id == "" {
		_ = unix.Unlinkat(fd, tmp, 0)
		return "", false, ErrUnsafe
	}
	s.prune(fd, id)
	return id, cut, nil
}

type stored struct {
	name string
	mod  int64
}

// prune removes the oldest entries over the limit, never keep, and temp files older than tempAge. Names that
// are neither an id nor a temp file are left alone. A file another hook removed first is fine.
func (s *Store) prune(fd int, keep string) {
	dup, err := unix.Dup(fd)
	if err != nil {
		return
	}
	d := os.NewFile(uintptr(dup), s.Dir)
	defer func() { _ = d.Close() }()
	infos, err := d.Readdir(-1)
	if err != nil {
		return
	}
	var entries []stored
	old := s.now().Add(-tempAge).UnixNano()
	for _, fi := range infos {
		name, mod := fi.Name(), fi.ModTime().UnixNano()
		switch {
		case name == keep:
			// The entry just written is never pruned, whatever its time says.
		case ValidID(name):
			entries = append(entries, stored{name, mod})
		case strings.HasPrefix(name, seenPrefix) && mod < s.now().Add(-seenAge).UnixNano():
			_ = unix.Unlinkat(fd, name, 0)
		case (strings.HasPrefix(name, tempPrefix) || strings.HasPrefix(name, spoolPrefix)) && mod < old:
			_ = unix.Unlinkat(fd, name, 0)
		}
	}
	over := len(entries) + 1 - s.maxEntries() // keep is the one more
	if over <= 0 {
		return
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].mod != entries[j].mod {
			return entries[i].mod < entries[j].mod
		}
		return entries[i].name < entries[j].name
	})
	for _, e := range entries[:over] {
		_ = unix.Unlinkat(fd, e.name, 0)
	}
}

// Get returns the stored text of id. The id is checked against its alphabet first; the entry
// must be a regular file of this user; a broken or oversized entry is ErrCorrupt.
func (s *Store) Get(id string) (string, error) {
	if !ValidID(id) {
		return "", ErrBadID
	}
	fd, err := s.openDir(false)
	if err != nil {
		return "", err
	}
	defer func() { _ = unix.Close(fd) }()
	efd, err := unix.Openat(fd, id, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return "", ErrNotFound
		}
		return "", ErrUnsafe
	}
	f := os.NewFile(uintptr(efd), id)
	defer func() { _ = f.Close() }()
	var st unix.Stat_t
	if err := unix.Fstat(efd, &st); err != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || int(st.Uid) != os.Geteuid() {
		return "", ErrUnsafe
	}
	// A stored entry is at most entryBytes and the cut line; more is a corrupt or foreign file.
	max := int64(s.entryBytes()) + 256
	zr, err := gzip.NewReader(io.LimitReader(f, max+(max>>4)+1024))
	if err != nil {
		return "", ErrCorrupt
	}
	data, err := io.ReadAll(io.LimitReader(zr, max+1))
	if err != nil || int64(len(data)) > max {
		return "", ErrCorrupt
	}
	return string(data), nil
}

// Spool makes an empty spool file in the store for the output of a command still running
// (0600, O_EXCL and O_NOFOLLOW, in the checked folder) and returns it with its name. Its size is
// bounded by the caller's collect limit; a spool left by a run that died is pruned like a temp
// file.
func (s *Store) Spool() (*os.File, string, error) {
	fd, err := s.openDir(true)
	if err != nil {
		return nil, "", err
	}
	defer func() { _ = unix.Close(fd) }()
	suffix, err := s.random(16)
	if err != nil {
		return nil, "", err
	}
	name := spoolPrefix + suffix
	sfd, err := unix.Openat(fd, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return nil, "", err
	}
	return os.NewFile(uintptr(sfd), name), name, nil
}

// RemoveSpool removes the spool file name; any other name is left alone.
func (s *Store) RemoveSpool(name string) {
	if !strings.HasPrefix(name, spoolPrefix) || strings.ContainsAny(name, "/\x00") {
		return
	}
	fd, err := s.openDir(false)
	if err != nil {
		return
	}
	defer func() { _ = unix.Close(fd) }()
	_ = unix.Unlinkat(fd, name, 0)
}
