//go:build unix

package run

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"slices"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The child of a context read. The guest agent starts
// its own binary as `aviary-guest context-read` with the agent's uid, gid and
// groups; this code runs there, never as root. It reads one request as JSON
// on standard input and writes one answer as JSON on standard output.
//
// Every part of a path is opened from the descriptor of the one before with
// O_NOFOLLOW: a link anywhere is refused, so nothing outside the entry is read.

// Limits of the walk of a folder entry.
const (
	// contextDepth is how many levels of a folder entry are listed: its own
	// files are level 1.
	contextDepth = 3
	// contextLookedAt bounds the folder entries read in one walk.
	contextLookedAt = 4096
	// contextRequestBytes bounds the request on standard input.
	contextRequestBytes = 16 * 1024
)

// The operations of a context child request.
const (
	contextOpList = "list"
	contextOpRead = "read"
)

// contextChildRequest is what the guest agent sends its child. Base and Path
// come from the accepted configureRun, never from the host's request.
type contextChildRequest struct {
	Base   string `json:"base"`
	Path   string `json:"path"`
	Folder bool   `json:"folder"`
	Op     string `json:"op"`
	Index  int64  `json:"index"`
}

type contextChildFile struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
}

// contextChildAnswer is the child's answer. The parent checks it against the
// protocol's limits; it does not trust it.
type contextChildAnswer struct {
	Status    string             `json:"status"`
	Files     []contextChildFile `json:"files,omitempty"`
	Size      int64              `json:"size,omitempty"`
	Data      []byte             `json:"data,omitempty"`
	Truncated bool               `json:"truncated,omitempty"`
}

// ServeContextRead is the command `aviary-guest context-read`. It answers
// one request; a malformed request exits 2 with nothing written.
func ServeContextRead(in io.Reader, out io.Writer) int {
	raw, err := io.ReadAll(io.LimitReader(in, contextRequestBytes+1))
	if err != nil || len(raw) > contextRequestBytes {
		return 2
	}
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	var req contextChildRequest
	if err := dec.Decode(&req); err != nil {
		return 2
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return 2
	}
	if !strings.HasPrefix(req.Base, "/") || !proto.ValidContextName(req.Path) ||
		(req.Op != contextOpList && req.Op != contextOpRead) || req.Index < 0 {
		return 2
	}
	b, err := json.Marshal(contextAnswerFor(req))
	if err != nil {
		return 1
	}
	if _, err := out.Write(b); err != nil {
		return 1
	}
	return 0
}

// contextAnswerFor does the work of one request.
func contextAnswerFor(req contextChildRequest) contextChildAnswer {
	entry, isDir, status := openContextEntry(req.Base, req.Path, req.Folder)
	if status != proto.ContextStatusOK {
		return contextChildAnswer{Status: status}
	}
	defer func() { _ = unix.Close(entry) }()
	if !isDir {
		if req.Op == contextOpList {
			var st unix.Stat_t
			if err := unix.Fstat(entry, &st); err != nil {
				return contextChildAnswer{Status: proto.ContextStatusFailed}
			}
			return contextChildAnswer{Status: proto.ContextStatusOK,
				Files: []contextChildFile{{Name: "", Size: wireSize(st.Size)}}}
		}
		if req.Index != 0 {
			return contextChildAnswer{Status: proto.ContextStatusNotFound}
		}
		return readContextStart(entry)
	}
	files, status := listContextFolder(entry)
	if status != proto.ContextStatusOK {
		return contextChildAnswer{Status: status}
	}
	if req.Op == contextOpList {
		return contextChildAnswer{Status: proto.ContextStatusOK, Files: files}
	}
	if req.Index >= int64(len(files)) {
		return contextChildAnswer{Status: proto.ContextStatusNotFound}
	}
	parts := strings.Split(files[req.Index].Name, "/")
	dir, err := unix.Dup(entry)
	if err != nil {
		return contextChildAnswer{Status: proto.ContextStatusFailed}
	}
	for i, part := range parts {
		last := i == len(parts)-1
		next, status := openContextPart(dir, part, !last, !last)
		_ = unix.Close(dir)
		if status != proto.ContextStatusOK {
			return contextChildAnswer{Status: status}
		}
		dir = next
	}
	defer func() { _ = unix.Close(dir) }()
	return readContextStart(dir)
}

// openContextEntry opens the entry below base: a folder when folder is set,
// else a regular file. isDir tells which was opened.
func openContextEntry(base, rel string, folder bool) (fd int, isDir bool, status string) {
	fd, err := unix.Open(base, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		// O_DIRECTORY on a link gives ENOTDIR on some systems: say refused.
		var st unix.Stat_t
		if unix.Lstat(base, &st) == nil && uint32(st.Mode)&unix.S_IFMT == unix.S_IFLNK {
			return -1, false, proto.ContextStatusRefused
		}
		return -1, false, statusOfOpen(err)
	}
	parts := strings.Split(rel, "/")
	for i, part := range parts {
		last := i == len(parts)-1
		wantDir := !last || folder
		next, status := openContextPart(fd, part, wantDir, !last)
		_ = unix.Close(fd)
		if status != proto.ContextStatusOK {
			return -1, false, status
		}
		fd = next
	}
	return fd, folder, proto.ContextStatusOK
}

// openContextPart opens the name in the folder dir without following a link:
// a folder when wantDir is set, else a regular file. A link is refused. A
// part of another kind is notFound in the middle of a path and refused at its
// end. The kind is checked before the open, so a FIFO or a device is never
// opened, and with fstat after it, as the name may change in between.
func openContextPart(dir int, name string, wantDir, middle bool) (int, string) {
	var st unix.Stat_t
	if err := unix.Fstatat(dir, name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return -1, statusOfOpen(err)
	}
	if !kindFits(uint32(st.Mode), wantDir) {
		if uint32(st.Mode)&unix.S_IFMT == unix.S_IFLNK || !middle {
			return -1, proto.ContextStatusRefused
		}
		return -1, proto.ContextStatusNotFound
	}
	flags := unix.O_RDONLY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	if wantDir {
		flags |= unix.O_DIRECTORY
	} else {
		// A FIFO put here after the check must not block the open.
		flags |= unix.O_NONBLOCK
	}
	fd, err := unix.Openat(dir, name, flags, 0)
	if err != nil {
		return -1, statusOfOpen(err)
	}
	if err := unix.Fstat(fd, &st); err != nil {
		_ = unix.Close(fd)
		return -1, proto.ContextStatusFailed
	}
	if !kindFits(uint32(st.Mode), wantDir) {
		_ = unix.Close(fd)
		return -1, proto.ContextStatusRefused
	}
	return fd, proto.ContextStatusOK
}

func kindFits(mode uint32, wantDir bool) bool {
	if wantDir {
		return mode&unix.S_IFMT == unix.S_IFDIR
	}
	return mode&unix.S_IFMT == unix.S_IFREG
}

// statusOfOpen maps an error of an open or a stat: absent is notFound, a link
// (ELOOP, and EMLINK on some BSDs) or no permission is refused, the rest
// failed.
func statusOfOpen(err error) string {
	switch {
	case errors.Is(err, unix.ENOENT), errors.Is(err, unix.ENOTDIR):
		return proto.ContextStatusNotFound
	case errors.Is(err, unix.ELOOP), errors.Is(err, unix.EMLINK),
		errors.Is(err, unix.EACCES), errors.Is(err, unix.EPERM):
		return proto.ContextStatusRefused
	}
	return proto.ContextStatusFailed
}

// listContextFolder lists the regular files of the folder entry: up to
// contextDepth levels, at most proto.ContextListFiles, names relative to the
// entry and sorted by their bytes. Links, other kinds and names that are not
// clean or longer than proto.RelativePathBytes are skipped. At most
// contextLookedAt folder entries are read in all. The folders are walked in
// the order of their sorted names, so the same tree gives the same listing.
func listContextFolder(entry int) ([]contextChildFile, string) {
	w := contextWalk{budget: contextLookedAt}
	dir, err := unix.Dup(entry)
	if err != nil {
		return nil, proto.ContextStatusFailed
	}
	if !w.walk(dir, "", 1) {
		return nil, proto.ContextStatusFailed
	}
	slices.SortFunc(w.files, func(a, b contextChildFile) int { return strings.Compare(a.Name, b.Name) })
	return w.files, proto.ContextStatusOK
}

type contextWalk struct {
	budget int
	files  []contextChildFile
}

// walk lists the folder dir, which it closes. False only when the entry
// folder itself cannot be read.
func (w *contextWalk) walk(dir int, prefix string, depth int) bool {
	defer func() { _ = unix.Close(dir) }()
	if w.budget <= 0 {
		return true
	}
	names, ok := readNames(dir, w.budget)
	if !ok {
		return prefix != ""
	}
	w.budget -= len(names)
	slices.Sort(names)
	// A folder named memory is walked first, so the cap on the listing never drops the
	// memory files of a project behind its session transcripts.
	if i := slices.Index(names, "memory"); i > 0 {
		names = slices.Concat([]string{"memory"}, names[:i], names[i+1:])
	}
	for _, name := range names {
		if len(w.files) >= proto.ContextListFiles {
			return true
		}
		full := prefix + name
		if !proto.ValidContextName(full) {
			continue
		}
		var st unix.Stat_t
		if err := unix.Fstatat(dir, name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
			continue
		}
		switch uint32(st.Mode) & unix.S_IFMT {
		case unix.S_IFREG:
			w.files = append(w.files, contextChildFile{Name: full, Size: wireSize(st.Size)})
		case unix.S_IFDIR:
			if depth >= contextDepth {
				continue
			}
			sub, status := openContextPart(dir, name, true, false)
			if status != proto.ContextStatusOK {
				continue
			}
			w.walk(sub, full+"/", depth+1)
		}
	}
	return true
}

// readNames reads at most n names of the folder dir, without closing dir.
func readNames(dir, n int) ([]string, bool) {
	dup, err := unix.Dup(dir)
	if err != nil {
		return nil, false
	}
	unix.CloseOnExec(dup)
	f := os.NewFile(uintptr(dup), "folder")
	defer func() { _ = f.Close() }()
	names, err := f.Readdirnames(n)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, false
	}
	return names, true
}

// readContextStart reads at most proto.ContextDataBytes of the start of the
// open regular file fd, and no more than its size at fstat: a file that grows
// meanwhile gives its old size, one that shrinks gives less data.
func readContextStart(fd int) contextChildAnswer {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil || st.Size < 0 {
		return contextChildAnswer{Status: proto.ContextStatusFailed}
	}
	n := min(st.Size, int64(proto.ContextDataBytes))
	buf := make([]byte, n)
	got := 0
	for got < len(buf) {
		k, err := unix.Pread(fd, buf[got:], int64(got))
		if k > 0 {
			got += k
		}
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return contextChildAnswer{Status: proto.ContextStatusFailed}
		}
		if k == 0 {
			break
		}
	}
	data := buf[:got]
	return contextChildAnswer{Status: proto.ContextStatusOK, Size: wireSize(st.Size), Data: data,
		Truncated: int64(len(data)) < st.Size}
}

// wireSize is a file size as the protocol carries it: a size over
// proto.MaxSafeInteger (a sparse file can claim one) is reported as
// proto.MaxSafeInteger, so one such file does not make the whole answer fail
// the protocol check.
func wireSize(size int64) int64 {
	return min(max(size, 0), proto.MaxSafeInteger)
}
