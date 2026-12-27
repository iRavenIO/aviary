package hook

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

// A long output is saved to a file the
// agent's user owns, and the tool response keeps a notice, the start and the
// end. Every failure here means "no file": the caller then does what the hook
// did before (cut at TextLimit).

const (
	// SaveLimit is the largest Bash output (stdout plus stderr) kept inline.
	SaveLimit = 4 * 1024
	// HeadBytes and TailBytes are what the replacement keeps of a saved output.
	HeadBytes = 1024
	TailBytes = 3 * 1024
	// ReportBytes is what the replacement keeps of a saved subagent report.
	ReportBytes = 3 * 1024
	// DiskLimit is the most the output folder may hold.
	DiskLimit = 256 << 20

	stderrSeparator = "--- stderr ---"
)

// Variables a test may set.
var (
	// outDir is the output folder. Empty means the default.
	outDir = ""
	// diskLimit is the folder limit in bytes.
	diskLimit int64 = DiskLimit
	// callerUID is the user the hook runs as.
	callerUID = func() uint32 { return uint32(os.Getuid()) }
	// newName returns a new file name.
	newName = randomName
)

func randomName() string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err) // CapOutput recovers and prints nothing
	}
	return strconv.FormatInt(time.Now().UnixNano(), 10) + hex.EncodeToString(b[:]) + ".log"
}

func defaultDir() string {
	if x := os.Getenv("XDG_RUNTIME_DIR"); x != "" && filepath.IsAbs(x) {
		return filepath.Join(x, "aviary-out")
	}
	return "/tmp/aviary-out-" + strconv.FormatUint(uint64(callerUID()), 10)
}

// ownedBy reports whether the file belongs to uid. A file whose owner cannot be
// read does not.
func ownedBy(fi os.FileInfo, uid uint32) bool {
	st, ok := fi.Sys().(*syscall.Stat_t)
	return ok && st.Uid == uid
}

// openDir opens the output folder, creating it (0700) when missing. The open
// does not follow a link, and the folder must be a directory owned by the
// caller and closed to everyone else (checked on the open descriptor), so a
// link, a FIFO or another user's folder put in its place is never used.
func openDir(dir string) (int, bool) {
	if err := unix.Mkdir(dir, 0o700); err != nil && !errors.Is(err, unix.EEXIST) {
		return -1, false
	}
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, false
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFDIR ||
		uint32(st.Uid) != callerUID() || st.Mode&0o077 != 0 {
		_ = unix.Close(fd)
		return -1, false
	}
	return fd, true
}

func dirName() string {
	if outDir != "" {
		return outDir
	}
	return defaultDir()
}

type savedFile struct {
	name string
	size int64
	mod  time.Time
}

// makeRoom removes the oldest files of the folder open at fd until need more
// bytes fit under the limit. Every entry is looked at without following a link.
func makeRoom(fd int, need int64) bool {
	d, err := unix.Dup(fd)
	if err != nil {
		return false
	}
	f := os.NewFile(uintptr(d), "aviary-out")
	names, err := f.Readdirnames(-1)
	_ = f.Close()
	if err != nil {
		return false
	}
	// Every regular file counts toward the limit; only regular *.log files are
	// removed. Links, folders and other kinds are ignored.
	var files []savedFile
	var total int64
	for _, name := range names {
		var st unix.Stat_t
		if unix.Fstatat(fd, name, &st, unix.AT_SYMLINK_NOFOLLOW) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG {
			continue
		}
		total += st.Size
		if strings.HasSuffix(name, ".log") {
			files = append(files, savedFile{name, st.Size, time.Unix(st.Mtim.Unix())})
		}
	}
	sort.Slice(files, func(i, j int) bool {
		if !files[i].mod.Equal(files[j].mod) {
			return files[i].mod.Before(files[j].mod)
		}
		return files[i].name < files[j].name
	})
	for _, f := range files {
		if total+need <= diskLimit {
			break
		}
		if unix.Unlinkat(fd, f.name, 0) == nil {
			total -= f.size
		}
	}
	return total+need <= diskLimit
}

// MinGain is how much smaller than the original a replacement must be. A
// replacement that saves less is not worth a file: the output stays as it is.
const MinGain = 1024

// saveFile writes content to a new file in the output folder. build makes the
// replacement text from the file's path; the file is written only when the
// replacement is at least MinGain bytes smaller than original bytes. It returns
// the replacement, and false on any failure or when nothing is gained, leaving
// no file.
func saveFile(content string, original int, build func(path string) string) (string, bool) {
	// The gain is judged first, so nothing is created for an output that is not
	// worth a file.
	path := filepath.Join(dirName(), newName())
	replacement := build(path)
	if len(replacement)+MinGain > original {
		return "", false
	}
	name := filepath.Base(path)
	fd, ok := openDir(filepath.Dir(path))
	if !ok {
		return "", false
	}
	defer func() { _ = unix.Close(fd) }()
	if !makeRoom(fd, int64(len(content))) {
		return "", false
	}
	// Mode 0600 at creation; a umask can only remove bits. O_EXCL and O_NOFOLLOW
	// refuse a name that exists, as a file, a link, a FIFO or a folder.
	wfd, err := unix.Openat(fd, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return "", false
	}
	f := os.NewFile(uintptr(wfd), name)
	_, werr := f.WriteString(content)
	cerr := f.Close()
	if werr != nil || cerr != nil {
		_ = unix.Unlinkat(fd, name, 0)
		return "", false
	}
	return replacement, true
}

func countLines(s string) int {
	n := strings.Count(s, "\n")
	if s != "" && !strings.HasSuffix(s, "\n") {
		n++
	}
	return n
}

// headTail returns the first head and the last tail bytes of s, moved inward to
// UTF-8 boundaries. s is longer than head+tail.
func headTail(s string, head, tail int) (string, string) {
	h := head
	for h > 0 && !utf8.RuneStart(s[h]) {
		h--
	}
	t := len(s) - tail
	for t < len(s) && !utf8.RuneStart(s[t]) {
		t++
	}
	return s[:h], s[t:]
}

// saveBash saves stdout and stderr of a Bash response when together they are
// over SaveLimit. It returns the new stdout text and true on success.
func saveBash(stdout, stderr string) (string, bool) {
	if len(stdout)+len(stderr) <= SaveLimit {
		return "", false
	}
	content := stdout
	if stderr != "" {
		if content != "" && !strings.HasSuffix(content, "\n") {
			content += "\n"
		}
		content += stderrSeparator + "\n" + stderr
	}
	head, tail := headTail(content, HeadBytes, TailBytes)
	return saveFile(content, len(stdout)+len(stderr), func(path string) string {
		notice := "[Aviary saved the full output to " + path + ": " +
			sizeOf(len(stdout)+len(stderr), countLines(stdout)+countLines(stderr))
		if stderr != "" {
			notice += " The file holds stdout, then stderr."
		}
		return notice + "\n" + head + "\n[...]\n" + tail
	})
}

// nameBash is saveBash for an output that already lies whole in the file at path: the notice
// names that file and nothing is written.
func nameBash(path, stdout string) (string, bool) {
	if len(stdout) <= SaveLimit {
		return "", false
	}
	head, tail := headTail(stdout, HeadBytes, TailBytes)
	replacement := "[The full output is in " + path + ": " + sizeOf(len(stdout), countLines(stdout)) +
		"\n" + head + "\n[...]\n" + tail
	if len(replacement)+MinGain > len(stdout) {
		return "", false
	}
	return replacement, true
}

func sizeOf(bytes, lines int) string {
	return strconv.Itoa(bytes) + " bytes, " + strconv.Itoa(lines) + " lines. The start and the end follow.]"
}

// saveReport saves a subagent report over SaveLimit and returns the text that
// replaces it: its first ReportBytes and the path.
func saveReport(text string) (string, bool) {
	if len(text) <= SaveLimit {
		return "", false
	}
	head, _ := headTail(text, ReportBytes, 0)
	return saveFile(text, len(text), func(path string) string {
		return head + "\n[Aviary saved the full report to " + path + ": " + strconv.Itoa(len(text)) +
			" bytes, " + strconv.Itoa(countLines(text)) + " lines. Only the start is shown.]"
	})
}
