package sift

import (
	"bytes"
	"compress/gzip"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// clock is an injected clock that steps one second per call.
type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(time.Second)
	return c.t
}

func testStore(t *testing.T) *Store {
	t.Helper()
	s := NewStore(filepath.Join(t.TempDir(), "cache", "aviary-sift"))
	c := &clock{t: time.Date(2026, 12, 22, 0, 0, 0, 0, time.UTC)}
	s.Now = c.now
	return s
}

func TestStorePutGetModes(t *testing.T) {
	s := testStore(t)
	id, cut, err := s.Put("one\ntwo\n")
	if err != nil || cut || !ValidID(id) {
		t.Fatalf("put: %q %v %v", id, cut, err)
	}
	got, err := s.Get(id)
	if err != nil || got != "one\ntwo\n" {
		t.Fatalf("get: %q %v", got, err)
	}
	st, err := os.Lstat(s.Dir)
	if err != nil || st.Mode().Perm() != 0o700 || !st.IsDir() {
		t.Fatalf("folder mode %v %v", st.Mode(), err)
	}
	fi, err := os.Lstat(filepath.Join(s.Dir, id))
	if err != nil || fi.Mode().Perm() != 0o600 || !fi.Mode().IsRegular() {
		t.Fatalf("entry mode %v %v", fi.Mode(), err)
	}
	// The entry is gzip.
	raw, _ := os.ReadFile(filepath.Join(s.Dir, id))
	if zr, err := gzip.NewReader(bytes.NewReader(raw)); err != nil {
		t.Fatalf("not gzip: %v", err)
	} else {
		_ = zr.Close()
	}
}

// Negative: a folder of this user with a wider mode is narrowed to 0700.
func TestStoreNarrowsFolder(t *testing.T) {
	s := testStore(t)
	if err := os.MkdirAll(s.Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(s.Dir, 0o777); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	if st, _ := os.Lstat(s.Dir); st.Mode().Perm() != 0o700 {
		t.Fatalf("mode %v", st.Mode())
	}
}

func TestStoreEntryLimitKeepsHeadAndTail(t *testing.T) {
	s := testStore(t)
	s.EntryBytes = 1000
	text := strings.Repeat("a", 600) + strings.Repeat("m", 300) + strings.Repeat("z", 600)
	id, cut, err := s.Put(text)
	if err != nil || !cut {
		t.Fatalf("put: %v %v", cut, err)
	}
	got, err := s.Get(id)
	if err != nil {
		t.Fatal(err)
	}
	want := strings.Repeat("a", 500) + "\n[Aviary stored the first and last 500 bytes of this output: 500 bytes in the middle were not kept]\n" + strings.Repeat("z", 500)
	if got != want {
		t.Fatalf("got %q", got)
	}
	// The default limit says MiB.
	if !strings.Contains(sizeText(EntryHalf), "5 MiB") {
		t.Fatal(sizeText(EntryHalf))
	}
}

func TestStoreKeepsNewestEntries(t *testing.T) {
	s := testStore(t)
	s.MaxEntries = 3
	var ids []string
	for i := range 5 {
		id, _, err := s.Put(fmt.Sprint("entry ", i))
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	for i, id := range ids {
		_, err := s.Get(id)
		if i < 2 && !errors.Is(err, ErrNotFound) {
			t.Fatalf("entry %d still there: %v", i, err)
		}
		if i >= 2 && err != nil {
			t.Fatalf("entry %d: %v", i, err)
		}
	}
	names, _ := os.ReadDir(s.Dir)
	if len(names) != 3 {
		t.Fatalf("%d files", len(names))
	}
}

// Negative: a link in the folder's place is not followed: no write lands in its target.
func TestStoreFolderLinkIsNotFollowed(t *testing.T) {
	s := testStore(t)
	target := t.TempDir()
	if err := os.MkdirAll(filepath.Dir(s.Dir), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, s.Dir); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.Put("secret"); !errors.Is(err, ErrUnsafe) {
		t.Fatalf("put through a link: %v", err)
	}
	if names, _ := os.ReadDir(target); len(names) != 0 {
		t.Fatalf("wrote into the link's target: %v", names)
	}
	if _, err := s.Get("abcdefgh"); !errors.Is(err, ErrUnsafe) {
		t.Fatalf("get through a link: %v", err)
	}
	// A file in the folder's place.
	s2 := testStore(t)
	_ = os.MkdirAll(filepath.Dir(s2.Dir), 0o700)
	_ = os.WriteFile(s2.Dir, []byte("x"), 0o600)
	if _, _, err := s2.Put("x"); err == nil {
		t.Fatal("put into a file")
	}
}

// Negative: an entry that is a link is not followed.
func TestStoreEntryLinkIsNotFollowed(t *testing.T) {
	s := testStore(t)
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "outside")
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write([]byte("outside text"))
	_ = zw.Close()
	_ = os.WriteFile(outside, buf.Bytes(), 0o600)
	if err := os.Symlink(outside, filepath.Join(s.Dir, "linkxxxx")); err != nil {
		t.Fatal(err)
	}
	if got, err := s.Get("linkxxxx"); !errors.Is(err, ErrUnsafe) {
		t.Fatalf("followed the link: %q %v", got, err)
	}
}

// Negative: an id outside the alphabet never becomes a path.
func TestStoreBadIDs(t *testing.T) {
	s := testStore(t)
	for _, id := range []string{"", "../../et", "ABCDEFGH", "abcdefg1", "abcdefghi", "abc/efgh", ".tmp-abc", "abcdefg\x00"} {
		if _, err := s.Get(id); !errors.Is(err, ErrBadID) {
			t.Errorf("%q: %v", id, err)
		}
	}
	if _, err := s.Get("abcdefgh"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing store: %v", err)
	}
}

// Negative: a corrupt entry and a gzip bomb are refused, not read into memory without limit.
func TestStoreCorruptEntry(t *testing.T) {
	s := testStore(t)
	s.EntryBytes = 1000
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(s.Dir, "corrupta"), []byte("not gzip"), 0o600)
	if _, err := s.Get("corrupta"); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("corrupt: %v", err)
	}
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write(bytes.Repeat([]byte("a"), 100000))
	_ = zw.Close()
	_ = os.WriteFile(filepath.Join(s.Dir, "bombbomb"), buf.Bytes(), 0o600)
	if _, err := s.Get("bombbomb"); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("bomb: %v", err)
	}
	full := buf.Bytes()
	_ = os.WriteFile(filepath.Join(s.Dir, "cutcutcu"), full[:len(full)/2], 0o600)
	if _, err := s.Get("cutcutcu"); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("truncated: %v", err)
	}
}

// Negative: an entry of another user is refused. Making one needs root.
func TestStoreEntryOfAnotherOwner(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root to make a file of another user")
	}
	s := testStore(t)
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(s.Dir, "otherown")
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write([]byte("planted"))
	_ = zw.Close()
	_ = os.WriteFile(p, buf.Bytes(), 0o644)
	if err := os.Chown(p, 65534, 65534); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Get("otherown"); !errors.Is(err, ErrUnsafe) {
		t.Fatalf("read a file of another user: %v", err)
	}
	if err := os.Chown(s.Dir, 65534, 65534); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.Put("y"); !errors.Is(err, ErrUnsafe) {
		t.Fatalf("wrote into a folder of another user: %v", err)
	}
}

// Two hooks at once: every write lands whole, the limit holds and no temp file stays.
func TestStoreTwoWritersAtOnce(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "aviary-sift")
	c := &clock{t: time.Date(2026, 12, 22, 0, 0, 0, 0, time.UTC)}
	var wg sync.WaitGroup
	ids := make([]string, 40)
	errs := make([]error, 40)
	for i := range ids {
		wg.Add(1)
		go func() {
			defer wg.Done()
			s := NewStore(dir)
			s.Now, s.MaxEntries = c.now, 10
			ids[i], _, errs[i] = s.Put(strings.Repeat(fmt.Sprint(i, " "), 1000))
		}()
	}
	wg.Wait()
	for i, err := range errs {
		if err != nil {
			t.Fatalf("writer %d: %v", i, err)
		}
	}
	names, _ := os.ReadDir(dir)
	if len(names) > 10 || len(names) == 0 {
		t.Fatalf("%d files", len(names))
	}
	s := NewStore(dir)
	for _, n := range names {
		if strings.HasPrefix(n.Name(), tempPrefix) {
			t.Fatalf("temp file left: %s", n.Name())
		}
		if got, err := s.Get(n.Name()); err != nil || len(got) == 0 {
			t.Fatalf("entry %s: %v", n.Name(), err)
		}
	}
}

func TestStoreRemovesOldTempFiles(t *testing.T) {
	s := testStore(t)
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	tmp := filepath.Join(s.Dir, tempPrefix+"deadhook")
	_ = os.WriteFile(tmp, []byte("half"), 0o600)
	old := time.Date(2026, 12, 21, 0, 0, 0, 0, time.UTC)
	_ = os.Chtimes(tmp, old, old)
	fresh := filepath.Join(s.Dir, tempPrefix+"livehook")
	_ = os.WriteFile(fresh, []byte("half"), 0o600)
	now := time.Date(2026, 12, 22, 0, 0, 30, 0, time.UTC)
	_ = os.Chtimes(fresh, now, now)
	if _, _, err := s.Put("y"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(tmp); !os.IsNotExist(err) {
		t.Fatal("old temp file stays")
	}
	if _, err := os.Lstat(fresh); err != nil {
		t.Fatal("a running hook's temp file was removed")
	}
}

func TestRecallLine(t *testing.T) {
	if got := RecallLine(12, "abcdefgh"); got != "[Aviary sifted this output: 12 lines left out. Full output: aviary-sift recall abcdefgh]" {
		t.Fatal(got)
	}
	if RecallLineBytes(12) != len(RecallLine(12, "abcdefgh")) {
		t.Fatal("RecallLineBytes")
	}
}

func recall(t *testing.T, dir string, args ...string) (int, string, string) {
	t.Helper()
	var out, errOut bytes.Buffer
	code := Recall(append([]string{"recall"}, args...), dir, &out, &errOut)
	return code, out.String(), errOut.String()
}

func TestRecallOptions(t *testing.T) {
	s := testStore(t)
	id, _, err := s.Put("l1\nl2 error\nl3\nl4 error\nl5\n")
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		args []string
		code int
		out  string
	}{
		{[]string{id}, 0, "l1\nl2 error\nl3\nl4 error\nl5\n"},
		{[]string{id, "--from", "2", "--lines", "2"}, 0, "l2 error\nl3\n"},
		{[]string{id, "--from=4"}, 0, "l4 error\nl5\n"},
		{[]string{id, "--lines", "0"}, 0, ""},
		{[]string{id, "--from", "99"}, 0, ""},
		{[]string{id, "--grep", "err+or"}, 0, "2:l2 error\n4:l4 error\n"},
		{[]string{"--grep", "error", "--from", "3", id}, 0, "4:l4 error\n"},
		{[]string{id, "--grep", "nothing"}, 1, ""},
		{[]string{id, "--from", "0"}, 2, ""},
		{[]string{id, "--lines", "-1"}, 2, ""},
		{[]string{id, "--grep", "("}, 2, ""},
		{[]string{id, "--bogus", "1"}, 2, ""},
		{[]string{id, "--from"}, 2, ""},
		{[]string{}, 2, ""},
		{[]string{id, id}, 2, ""},
	}
	for _, c := range cases {
		code, out, _ := recall(t, s.Dir, c.args...)
		if code != c.code || out != c.out {
			t.Errorf("%q: code %d out %q", c.args, code, out)
		}
	}
	var out, errOut bytes.Buffer
	if code := Recall([]string{"other"}, s.Dir, &out, &errOut); code != RecallUsage {
		t.Fatalf("other subcommand: %d", code)
	}
}

// Negative: a missing id says so and exits 1; a bad id exits 1 before any path is made.
func TestRecallMissingAndBadID(t *testing.T) {
	s := testStore(t)
	if _, _, err := s.Put("x"); err != nil {
		t.Fatal(err)
	}
	code, out, errOut := recall(t, s.Dir, "abcdefgh")
	if code != 1 || out != "" || !strings.Contains(errOut, "no stored output with id abcdefgh") {
		t.Fatalf("missing: %d %q %q", code, out, errOut)
	}
	code, _, errOut = recall(t, s.Dir, "../../../etc/passwd")
	if code != 1 || !strings.Contains(errOut, "not a valid id") {
		t.Fatalf("bad id: %d %q", code, errOut)
	}
	_ = os.WriteFile(filepath.Join(s.Dir, "brokenxx"), []byte("junk"), 0o600)
	code, _, errOut = recall(t, s.Dir, "brokenxx")
	if code != 1 || !strings.Contains(errOut, "cannot be read") {
		t.Fatalf("corrupt: %d %q", code, errOut)
	}
}

// Prune never removes the entry just written, even when its time is the oldest.
func TestPruneKeepsTheNewEntry(t *testing.T) {
	s := testStore(t)
	s.MaxEntries = 2
	for i := range 2 {
		if _, _, err := s.Put(fmt.Sprint("newer ", i)); err != nil {
			t.Fatal(err)
		}
	}
	// A clock that went back: the new entry is the oldest by time.
	s.Now = func() time.Time { return time.Date(2000, 1, 1, 0, 0, 0, 0, time.UTC) }
	id, _, err := s.Put("the new one")
	if err != nil {
		t.Fatal(err)
	}
	if got, err := s.Get(id); err != nil || got != "the new one" {
		t.Fatalf("the new entry was pruned: %v", err)
	}
	if names, _ := os.ReadDir(s.Dir); len(names) != 2 {
		t.Fatalf("%d entries", len(names))
	}
}

// Recall prints at most RecallBytes and says how to get the next part.
func TestRecallPrintsPartsOfLongOutput(t *testing.T) {
	s := testStore(t)
	var b strings.Builder
	for i := 1; i <= 5000; i++ {
		fmt.Fprintf(&b, "line %d of the output\n", i)
	}
	text := b.String()
	id, _, err := s.Put(text)
	if err != nil {
		t.Fatal(err)
	}
	code, out, _ := recall(t, s.Dir, id)
	if code != 0 || len(out) > RecallBytes+200 || !strings.HasPrefix(out, "line 1 of") {
		t.Fatalf("code %d, %d bytes", code, len(out))
	}
	last := out[strings.LastIndexByte(strings.TrimSuffix(out, "\n"), '\n')+1:]
	if !strings.Contains(last, "Next part: aviary-sift recall "+id+" --from ") {
		t.Fatalf("last line %q", last)
	}
	// The next part starts where the first stopped.
	var n int
	_, _ = fmt.Sscanf(last[strings.Index(last, "--from ")+7:], "%d", &n)
	_, out2, _ := recall(t, s.Dir, id, "--from", fmt.Sprint(n))
	if !strings.HasPrefix(out2, fmt.Sprintf("line %d of", n)) || !strings.Contains(out, fmt.Sprintf("line %d of", n-1)) {
		t.Fatalf("parts do not join at line %d", n)
	}
	// One line longer than a part, read with --bytes.
	long := strings.Repeat("0123456789", 6000)
	id2, _, _ := s.Put(long)
	_, out, _ = recall(t, s.Dir, id2)
	if !strings.Contains(out, "--bytes ") || len(out) > RecallBytes+300 {
		t.Fatalf("long line: %d bytes", len(out))
	}
	_, out, _ = recall(t, s.Dir, id2, "--bytes", "10-19")
	if out != "0123456789" {
		t.Fatalf("bytes: %q", out)
	}
	_, out, _ = recall(t, s.Dir, id2, "--bytes", "0-59999")
	if !strings.Contains(out, "--bytes 24576-59999") {
		t.Fatalf("bytes next: %q", out[len(out)-120:])
	}
	for _, bad := range [][]string{{id2, "--bytes", "5-1"}, {id2, "--bytes", "x"}, {id2, "--bytes", "1-2", "--from", "2"}} {
		if code, _, _ := recall(t, s.Dir, bad...); code != RecallUsage {
			t.Errorf("%q: %d", bad, code)
		}
	}
	var o, e bytes.Buffer
	Recall([]string{"recall"}, s.Dir, &o, &e)
	if !strings.Contains(e.String(), "--bytes A-B") || !strings.Contains(e.String(), "24 KiB") {
		t.Fatalf("usage: %q", e.String())
	}
}
