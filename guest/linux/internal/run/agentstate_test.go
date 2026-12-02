//go:build unix

package run

import (
	"bytes"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// readTransfer reads a whole transfer as the host will: frames, decode, the
// receiver's checks. It returns the records with their bytes.
func readTransfer(t *testing.T, raw []byte, persist []string) (map[string]string, map[string]int64, *proto.BulkReceiver, error) {
	t.Helper()
	r := proto.NewBulkReader(bytes.NewReader(raw))
	recv := proto.NewBulkReceiver(persist)
	data := map[string]string{}
	modes := map[string]int64{}
	var cur string
	for {
		f, err := r.ReadFrame()
		if errors.Is(err, io.EOF) {
			return data, modes, recv, recv.Finish()
		}
		if err != nil {
			return data, modes, recv, err
		}
		m, err := proto.DecodeBulkFrame(f)
		if err != nil {
			return data, modes, recv, err
		}
		if err := recv.Take(m); err != nil {
			return data, modes, recv, err
		}
		switch m := m.(type) {
		case proto.BulkFile:
			cur = m.Path
			data[cur] = ""
			modes[cur] = m.Mode
		case proto.BulkData:
			data[cur] += string(m.Bytes)
		}
	}
}

func write(t *testing.T, path, text string, mode os.FileMode) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), mode); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

// shortTemp is a folder with a short path, so a socket can be bound in it.
func shortTemp(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "as")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func TestSaveSkipsLinksDevicesSocketsAndPipes(t *testing.T) {
	home := shortTemp(t)
	outside := t.TempDir()
	write(t, filepath.Join(outside, "secret"), "outside", 0o600)
	write(t, filepath.Join(home, ".claude/a"), "kept", 0o640)
	write(t, filepath.Join(home, ".claude/sub/b"), "deep", 0o600)
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(os.Symlink(filepath.Join(outside, "secret"), filepath.Join(home, ".claude/link")))
	must(os.Symlink(outside, filepath.Join(home, ".claude/folderlink")))
	must(unix.Mkfifo(filepath.Join(home, ".claude/fifo"), 0o600))
	l, err := net.Listen("unix", filepath.Join(home, ".claude/sock"))
	must(err)
	defer func() { _ = l.Close() }()
	write(t, filepath.Join(home, ".claude/bad\nname"), "x", 0o600)
	skipped := int64(5)
	if os.Geteuid() == 0 {
		must(unix.Mknod(filepath.Join(home, ".claude/null"), unix.S_IFCHR|0o600, int(unix.Mkdev(1, 3))))
		skipped++
	}
	// A persist entry that is a link, and one with a link on the way.
	must(os.Symlink(outside, filepath.Join(home, ".entrylink")))
	must(os.Symlink(outside, filepath.Join(home, ".waylink")))
	skipped += 2
	persist := []string{"~/.claude", "~/.entrylink", "~/.waylink/x", "~/.missing"}

	var out bytes.Buffer
	res, err := SaveAgentState(home, os.Getuid(), persist, &out)
	must(err)
	want := proto.BulkResult{Files: 2, Bytes: 8, Skipped: skipped}
	if res != want {
		t.Errorf("result %+v, want %+v", res, want)
	}
	data, modes, recv, err := readTransfer(t, out.Bytes(), persist)
	must(err)
	if recv.Result() != want {
		t.Errorf("end frame %+v, want %+v", recv.Result(), want)
	}
	if !reflect.DeepEqual(data, map[string]string{".claude/a": "kept", ".claude/sub/b": "deep"}) {
		t.Errorf("records %q", data)
	}
	if modes[".claude/a"] != 0o640 {
		t.Errorf("mode %o", modes[".claude/a"])
	}
}

func TestClassifySkipsDevices(t *testing.T) {
	for mode, want := range map[uint32]fileKind{
		unix.S_IFREG | 0o644: kindFile, unix.S_IFDIR | 0o755: kindFolder,
		unix.S_IFCHR | 0o600: kindSkip, unix.S_IFBLK | 0o600: kindSkip,
		unix.S_IFSOCK | 0o600: kindSkip, unix.S_IFIFO | 0o600: kindSkip,
		unix.S_IFLNK | 0o777: kindSkip,
	} {
		if got := classify(mode); got != want {
			t.Errorf("classify(%o) = %v, want %v", mode, got, want)
		}
	}
}

func TestSaveFileThatChangesWhileRead(t *testing.T) {
	home := t.TempDir()
	write(t, filepath.Join(home, ".s/grow"), "12345", 0o600)
	t.Cleanup(func() { stateFileOpened = nil })
	stateFileOpened = func(rel string, f *os.File) {
		g, err := os.OpenFile(filepath.Join(home, rel), os.O_APPEND|os.O_WRONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = g.WriteString(strings.Repeat("more", 100_000))
		_ = g.Close()
	}
	var out bytes.Buffer
	res, err := SaveAgentState(home, os.Getuid(), []string{"~/.s"}, &out)
	if err != nil {
		t.Fatal(err)
	}
	data, _, _, err := readTransfer(t, out.Bytes(), []string{"~/.s"})
	if err != nil || data[".s/grow"] != "12345" || res.Bytes != 5 {
		t.Fatalf("grown file: %q, %+v, %v", data, res, err)
	}

	// A file that shrinks fails the save, which ends with an abort frame.
	stateFileOpened = func(rel string, f *os.File) {
		_ = os.Truncate(filepath.Join(home, rel), 2)
	}
	out.Reset()
	if _, err := SaveAgentState(home, os.Getuid(), []string{"~/.s"}, &out); err == nil {
		t.Fatal("a shrunk file was saved")
	}
	_, _, recv, err := readTransfer(t, out.Bytes(), []string{"~/.s"})
	if err == nil || !recv.Aborted() {
		t.Fatalf("no abort after a failed save: %v", err)
	}
}

func TestSaveLimits(t *testing.T) {
	sparse := func(t *testing.T, path string, size int64) {
		t.Helper()
		write(t, path, "", 0o600)
		if err := os.Truncate(path, size); err != nil {
			t.Fatal(err)
		}
	}
	cases := map[string]func(t *testing.T, home string){
		"file": func(t *testing.T, home string) {
			sparse(t, filepath.Join(home, ".s/big"), proto.BulkFileBytes+1)
		},
		"total": func(t *testing.T, home string) {
			for _, n := range []string{"1", "2", "3", "4", "5"} {
				sparse(t, filepath.Join(home, ".s", n), proto.BulkFileBytes)
			}
		},
		"path": func(t *testing.T, home string) {
			// Built by descriptors: the whole path is longer than the Mac's
			// PATH_MAX.
			if err := os.Mkdir(filepath.Join(home, ".s"), 0o755); err != nil {
				t.Fatal(err)
			}
			dir, err := unix.Open(filepath.Join(home, ".s"), unix.O_RDONLY|unix.O_DIRECTORY, 0)
			if err != nil {
				t.Fatal(err)
			}
			for range 5 {
				name := strings.Repeat("d", 250)
				if err := unix.Mkdirat(dir, name, 0o755); err != nil {
					t.Fatal(err)
				}
				next, err := unix.Openat(dir, name, unix.O_RDONLY|unix.O_DIRECTORY, 0)
				_ = unix.Close(dir)
				if err != nil {
					t.Fatal(err)
				}
				dir = next
			}
			fd, err := unix.Openat(dir, "f", unix.O_CREAT|unix.O_WRONLY, 0o600)
			_ = unix.Close(dir)
			if err != nil {
				t.Fatal(err)
			}
			_ = unix.Close(fd)
		},
		"count": func(t *testing.T, home string) {
			dir := filepath.Join(home, ".s")
			if err := os.MkdirAll(dir, 0o755); err != nil {
				t.Fatal(err)
			}
			for i := range proto.BulkFiles + 1 {
				f, err := os.Create(filepath.Join(dir, "f"+strconv.Itoa(i)))
				if err != nil {
					t.Fatal(err)
				}
				_ = f.Close()
			}
		},
	}
	for name, make := range cases {
		t.Run(name, func(t *testing.T) {
			home := t.TempDir()
			make(t, home)
			var out bytes.Buffer
			_, err := SaveAgentState(home, os.Getuid(), []string{"~/.s"}, &out)
			if !errors.Is(err, ErrStateLimit) {
				t.Fatalf("err %v, want ErrStateLimit", err)
			}
			want, _ := proto.EncodeBulkFrame(proto.BulkAbort{})
			b, _ := want.Encode()
			if !bytes.Equal(out.Bytes(), b) {
				t.Errorf("the stream is %d bytes, want only the abort frame", out.Len())
			}
		})
	}
}

// stream builds a transfer from frames, without the receiver's checks.
func stream(t *testing.T, frames ...proto.BulkFrame) []byte {
	t.Helper()
	var b bytes.Buffer
	for _, m := range frames {
		if err := proto.WriteBulkFrame(&b, m); err != nil {
			t.Fatal(err)
		}
	}
	return b.Bytes()
}

func restore(t *testing.T, home string, persist []string, raw []byte) (proto.BulkResult, error) {
	t.Helper()
	return RestoreAgentState(home, os.Getuid(), os.Getgid(), persist, bytes.NewReader(raw))
}

func TestRestoreRefusesToLeaveTheHome(t *testing.T) {
	outside := t.TempDir()
	write(t, filepath.Join(outside, "target"), "untouched", 0o600)
	persist := []string{"~/.claude"}
	cases := map[string]func(home string) []byte{
		"outside persist": func(string) []byte {
			return stream(t, proto.BulkFile{Path: ".ssh/authorized_keys", Mode: 0o600},
				proto.BulkEnd{Files: 1})
		},
		"link on the way": func(home string) []byte {
			_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o700)
			_ = os.Symlink(outside, filepath.Join(home, ".claude/l"))
			return stream(t, proto.BulkFile{Path: ".claude/l/target", Mode: 0o600, Size: 1},
				proto.BulkData{Bytes: []byte("X")})
		},
		"entry is a link": func(home string) []byte {
			_ = os.Symlink(outside, filepath.Join(home, ".claude"))
			return stream(t, proto.BulkFile{Path: ".claude/target", Mode: 0o600, Size: 1},
				proto.BulkData{Bytes: []byte("X")})
		},
		"link in the last place": func(home string) []byte {
			_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o700)
			_ = os.Symlink(filepath.Join(outside, "target"), filepath.Join(home, ".claude/f"))
			return stream(t, proto.BulkFile{Path: ".claude/f", Mode: 0o600, Size: 1},
				proto.BulkData{Bytes: []byte("X")})
		},
		"climbs out": func(string) []byte {
			// Mode 0600 and size 0, then the path: the encoder would refuse it.
			p := append([]byte{0x01, 0x80, 0, 0, 0, 0, 0, 0, 0, 0}, ".claude/../../target"...)
			return append([]byte{0, 0, 0, byte(len(p)), proto.BulkTypeFile}, p...)
		},
	}
	for name, build := range cases {
		t.Run(name, func(t *testing.T) {
			home := t.TempDir()
			if _, err := restore(t, home, persist, build(home)); err == nil {
				t.Fatal("restored")
			}
			got, err := os.ReadFile(filepath.Join(outside, "target"))
			if err != nil || string(got) != "untouched" {
				t.Fatalf("outside file is %q, %v", got, err)
			}
			if entries, _ := os.ReadDir(outside); len(entries) != 1 {
				t.Fatalf("outside holds %d names", len(entries))
			}
			if _, err := os.Lstat(filepath.Join(home, ".ssh")); !os.IsNotExist(err) {
				t.Fatalf("a record outside persist was written: %v", err)
			}
		})
	}
}

func TestRestoreModesAndReplace(t *testing.T) {
	home := t.TempDir()
	outside := t.TempDir()
	// A hard link to an outside file is replaced, not written through.
	write(t, filepath.Join(outside, "shared"), "untouched", 0o644)
	if err := os.MkdirAll(filepath.Join(home, ".s"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(outside, "shared"), filepath.Join(home, ".s/hard")); err != nil {
		t.Fatal(err)
	}
	raw := stream(t,
		proto.BulkFile{Path: ".s/hard", Mode: 0o644, Size: 3}, proto.BulkData{Bytes: []byte("new")},
		proto.BulkFile{Path: ".s/none", Mode: 0},
		proto.BulkFile{Path: ".s/x/run", Mode: 0o755},
		proto.BulkFile{Path: ".s/x/y/grp", Mode: 0o640},
		proto.BulkEnd{Files: 4, Bytes: 3})
	res, err := restore(t, home, []string{"~/.s"}, raw)
	if err != nil {
		t.Fatal(err)
	}
	if res != (proto.BulkResult{Files: 4, Bytes: 3}) {
		t.Errorf("result %+v", res)
	}
	for path, want := range map[string]os.FileMode{
		".s/hard": 0o644, ".s/none": 0o600, ".s/x/run": 0o755, ".s/x/y/grp": 0o640,
		".s/x": os.ModeDir | 0o700, ".s/x/y": os.ModeDir | 0o700,
	} {
		st, err := os.Lstat(filepath.Join(home, path))
		if err != nil || st.Mode() != want {
			t.Errorf("%s: mode %v, want %v (%v)", path, st.Mode(), want, err)
		}
	}
	if got, _ := os.ReadFile(filepath.Join(home, ".s/hard")); string(got) != "new" {
		t.Errorf("hard is %q", got)
	}
	if got, _ := os.ReadFile(filepath.Join(outside, "shared")); string(got) != "untouched" {
		t.Errorf("outside file is %q", got)
	}
}

func TestRestoreNeedsTheEndFrame(t *testing.T) {
	for name, raw := range map[string][]byte{
		"cut":   stream(t, proto.BulkFile{Path: ".s/a", Mode: 0o600}),
		"abort": stream(t, proto.BulkFile{Path: ".s/a", Mode: 0o600}, proto.BulkAbort{}),
		"empty": nil,
	} {
		if _, err := restore(t, t.TempDir(), []string{"~/.s"}, raw); err == nil {
			t.Errorf("%s: restored", name)
		}
	}
}

// Plan ruling T18, E-1: every restore error says whether the stream from the
// host was not whole or the restore's own work failed.
func TestRestoreErrorClasses(t *testing.T) {
	file := proto.BulkFile{Path: ".s/a", Mode: 0o600, Size: 1}
	cases := map[string]struct {
		raw  []byte
		want error
	}{
		"cut":           {stream(t, file), ErrStateIncomplete},
		"abort":         {stream(t, file, proto.BulkData{Bytes: []byte("x")}, proto.BulkAbort{}), ErrStateIncomplete},
		"empty":         {nil, ErrStateIncomplete},
		"short header":  {[]byte{0, 0}, ErrStateIncomplete},
		"data outside":  {stream(t, proto.BulkData{Bytes: []byte("x")}), ErrStateIncomplete},
		"too much data": {stream(t, file, proto.BulkData{Bytes: []byte("xy")}), ErrStateIncomplete},
		"file too soon": {stream(t, file, proto.BulkFile{Path: ".s/b", Mode: 0o600}), ErrStateIncomplete},
		"end mismatch":  {stream(t, file, proto.BulkData{Bytes: []byte("x")}, proto.BulkEnd{Files: 1, Bytes: 9}), ErrStateIncomplete},
		"outside":       {stream(t, proto.BulkFile{Path: ".ssh/k", Mode: 0o600}), ErrRestoreWork},
		"sent twice":    {stream(t, proto.BulkFile{Path: ".s/a", Mode: 0o600}, proto.BulkFile{Path: ".s/a", Mode: 0o600}), ErrRestoreWork},
		"file on folder": {stream(t, proto.BulkFile{Path: ".s/a/b", Mode: 0o600},
			proto.BulkFile{Path: ".s/a", Mode: 0o600}), ErrRestoreWork},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			_, err := restore(t, t.TempDir(), []string{"~/.s"}, c.raw)
			if !errors.Is(err, c.want) {
				t.Fatalf("error %v, want %v", err, c.want)
			}
			other := ErrRestoreWork
			if c.want == ErrRestoreWork {
				other = ErrStateIncomplete
			}
			if errors.Is(err, other) {
				t.Fatalf("error %v is also %v", err, other)
			}
		})
	}
	// A home that cannot be opened is the guest's own failure.
	if _, err := restore(t, "/nonexistent-aviary-home", []string{"~/.s"}, nil); !errors.Is(err, ErrRestoreWork) {
		t.Fatalf("missing home: %v", err)
	}
}

func TestSaveThenRestore(t *testing.T) {
	src, dst := t.TempDir(), t.TempDir()
	write(t, filepath.Join(src, ".claude/settings.json"), "{}", 0o600)
	write(t, filepath.Join(src, ".claude/projects/p/log"), strings.Repeat("z", 600_000), 0o644)
	write(t, filepath.Join(src, ".gitconfig"), "[user]\n", 0o644)
	write(t, filepath.Join(src, ".other/no"), "not persisted", 0o600)
	persist := []string{"~/.claude", "~/.gitconfig"}
	var out bytes.Buffer
	saved, err := SaveAgentState(src, os.Getuid(), persist, &out)
	if err != nil {
		t.Fatal(err)
	}
	got, err := restore(t, dst, persist, out.Bytes())
	if err != nil || got != saved || got.Files != 3 {
		t.Fatalf("restore %+v %v, save %+v", got, err, saved)
	}
	for _, p := range []string{".claude/settings.json", ".claude/projects/p/log", ".gitconfig"} {
		a, _ := os.ReadFile(filepath.Join(src, p))
		b, _ := os.ReadFile(filepath.Join(dst, p))
		if !bytes.Equal(a, b) {
			t.Errorf("%s differs", p)
		}
	}
	if _, err := os.Stat(filepath.Join(dst, ".other")); !os.IsNotExist(err) {
		t.Errorf(".other was restored: %v", err)
	}
}

// C-10: a hard link and a file another user owns are skipped and counted.
func TestSaveSkipsHardLinksAndOtherOwners(t *testing.T) {
	home := shortTemp(t)
	outside := t.TempDir()
	write(t, filepath.Join(outside, "secret"), "root only", 0o600)
	write(t, filepath.Join(home, ".s/a"), "kept", 0o600)
	if err := os.Link(filepath.Join(outside, "secret"), filepath.Join(home, ".s/hard")); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	res, err := SaveAgentState(home, os.Getuid(), []string{"~/.s"}, &out)
	if err != nil {
		t.Fatal(err)
	}
	if want := (proto.BulkResult{Files: 1, Bytes: 4, Skipped: 1}); res != want {
		t.Errorf("result %+v, want %+v", res, want)
	}
	data, _, _, err := readTransfer(t, out.Bytes(), []string{"~/.s"})
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(data, map[string]string{".s/a": "kept"}) {
		t.Errorf("records %q", data)
	}

	// Another agent uid: no file of the tree is its own.
	out.Reset()
	res, err = SaveAgentState(home, os.Getuid()+1, []string{"~/.s"}, &out)
	if err != nil {
		t.Fatal(err)
	}
	if want := (proto.BulkResult{Skipped: 2}); res != want {
		t.Errorf("other owner: result %+v, want %+v", res, want)
	}
}

// C-10: a file linked a second time after the scan is skipped on send.
func TestSendSkipsAFileLinkedAfterTheScan(t *testing.T) {
	home := shortTemp(t)
	write(t, filepath.Join(home, ".s/a"), "x", 0o600)
	root, err := unix.Open(home, unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = unix.Close(root) }()
	guard := &stateGuard{uid: uint32(os.Getuid())}
	if err := unix.Fstat(root, &guard.home); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(home, ".s/a"), filepath.Join(home, "b")); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	sent, _, err := sendStateFile(root, guard, ".s/a", &out, make([]byte, 64), 0)
	if err != nil || sent || out.Len() != 0 {
		t.Fatalf("sent %v err %v, %d bytes written", sent, err, out.Len())
	}
}

// C-10: the guard keeps only a regular file with one link, owned by the
// agent, on the home's file system. Another file system cannot be mounted
// in a test without root, so its check is tested on a stat.
func TestStateGuard(t *testing.T) {
	var home unix.Stat_t
	if err := unix.Stat(t.TempDir(), &home); err != nil {
		t.Fatal(err)
	}
	g := &stateGuard{uid: 501, home: home}
	good := unix.Stat_t{Mode: unix.S_IFREG | 0o600, Nlink: 1, Uid: 501, Dev: home.Dev}
	if !g.keep(&good) || !g.onHome(&good) {
		t.Fatal("a plain file of the agent is not kept")
	}
	bad := map[string]func(st *unix.Stat_t){
		"two links":   func(st *unix.Stat_t) { st.Nlink = 2 },
		"root's":      func(st *unix.Stat_t) { st.Uid = 0 },
		"other fs":    func(st *unix.Stat_t) { st.Dev = home.Dev + 1 },
		"folder":      func(st *unix.Stat_t) { st.Mode = unix.S_IFDIR | 0o700 },
		"link":        func(st *unix.Stat_t) { st.Mode = unix.S_IFLNK | 0o777 },
		"no link yet": func(st *unix.Stat_t) { st.Nlink = 0 },
	}
	for name, change := range bad {
		st := good
		change(&st)
		if g.keep(&st) {
			t.Errorf("%s: kept", name)
		}
	}
	other := good
	other.Dev = home.Dev + 1
	if g.onHome(&other) {
		t.Error("another file system is on the home's")
	}
}

// C-11: the scan does not open a folder deeper than StateScanDepth. The file
// at the bottom would be beyond the path limit and refuse the whole save.
func TestSaveStopsAtTheDepthLimit(t *testing.T) {
	home := t.TempDir()
	if err := os.Mkdir(filepath.Join(home, ".s"), 0o755); err != nil {
		t.Fatal(err)
	}
	dir, err := unix.Open(filepath.Join(home, ".s"), unix.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		t.Fatal(err)
	}
	// .s is level 1; the folders below go down to level StateScanDepth+8.
	for range StateScanDepth + 7 {
		if err := unix.Mkdirat(dir, "d", 0o755); err != nil {
			t.Fatal(err)
		}
		next, err := unix.Openat(dir, "d", unix.O_RDONLY|unix.O_DIRECTORY, 0)
		_ = unix.Close(dir)
		if err != nil {
			t.Fatal(err)
		}
		dir = next
	}
	fd, err := unix.Openat(dir, "f", unix.O_CREAT|unix.O_WRONLY, 0o600)
	_ = unix.Close(dir)
	if err != nil {
		t.Fatal(err)
	}
	_ = unix.Close(fd)
	write(t, filepath.Join(home, ".s/top"), "top", 0o600)

	var out bytes.Buffer
	res, err := SaveAgentState(home, os.Getuid(), []string{"~/.s"}, &out)
	if err != nil {
		t.Fatal(err)
	}
	if want := (proto.BulkResult{Files: 1, Bytes: 3, Skipped: 1}); res != want {
		t.Errorf("result %+v, want %+v", res, want)
	}
}

// C-11: a folder with more names than the file limit is read in batches and
// the scan ends once the limit is passed, before the rest is read.
func TestSaveReadsNamesInBatches(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, ".s")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	total := proto.BulkFiles + 8*stateNameBatch
	for i := range total {
		f, err := os.Create(filepath.Join(dir, "f"+strconv.Itoa(i)))
		if err != nil {
			t.Fatal(err)
		}
		_ = f.Close()
	}
	read, most := 0, 0
	old := stateReadNames
	stateReadNames = func(f *os.File, n int) ([]string, error) {
		names, err := old(f, n)
		read += len(names)
		most = max(most, n, len(names))
		return names, err
	}
	defer func() { stateReadNames = old }()

	var out bytes.Buffer
	_, err := SaveAgentState(home, os.Getuid(), []string{"~/.s"}, &out)
	if !errors.Is(err, ErrStateLimit) {
		t.Fatalf("err %v, want ErrStateLimit", err)
	}
	if most > stateNameBatch {
		t.Errorf("%d names read at once, more than %d", most, stateNameBatch)
	}
	if read > proto.BulkFiles+stateNameBatch {
		t.Errorf("%d of %d names read; the scan went on after the limit", read, total)
	}
}

// C-14: the state alone decides whether a save may run. From startAgent on,
// before the agent has a process group, a save is refused.
func TestCollectStateAllowedByTheStateAlone(t *testing.T) {
	cases := []struct {
		st   state
		pgid int
		ok   bool
	}{
		{stateNew, 0, false},
		{stateConfiguring, 0, false},
		{stateConfigured, 0, true},
		{stateRunning, 0, false},
		{stateRunning, 42, false},
		{stateEnded, 0, true},
	}
	for _, c := range cases {
		r := &Runner{st: c.st, pgid: c.pgid}
		err := r.StateAllowed(false)
		if (err == nil) != c.ok {
			t.Errorf("state %d pgid %d: err %v, want allowed %v", c.st, c.pgid, err, c.ok)
		}
		if err != nil && !errors.Is(err, ErrRefused) {
			t.Errorf("state %d: err %v, want ErrRefused", c.st, err)
		}
	}
}
