package run

import (
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"

	"golang.org/x/sys/unix"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Saved agent state, the guest half (spec 12.1, 14.5; plan ruling T15).
//
// Restore writes the records the host sends into the agent user's home, after
// configureRun and before the agent starts. Save sends the regular files
// below the persist entries, after the agent has exited. The format and its
// checks are in proto/bulk.go.
//
// Both run as root with paths that are not to be trusted: on restore the host
// chose them, and on save the agent made the files. So every step below the
// home is made with openat on a descriptor and O_NOFOLLOW, as in homefiles.go:
// a link is never followed, on the way or in the last place.

// RestoredFolderMode is the mode of a folder a restore makes.
const RestoredFolderMode = 0o700

// RestoredFileModeBits are added to the mode of every restored file.
//
// Spec is silent: plan ruling T15 says "files with mode and 0600". Here a
// file gets the permission bits of its record with read and write for its
// owner added, so the agent can read it and the next save can too. A record
// never carries the setuid, setgid or sticky bit (proto.BulkModeMax).
const RestoredFileModeBits = 0o600

// stateFileOpened is called on save after a file was opened and its size
// read. Tests use it to change the file while it is read.
var stateFileOpened func(rel string, f *os.File)

// stateConf returns the run's configuration when a restore or a save may run
// now: a restore after a configureRun that worked and before startAgent, a
// save after a configureRun that worked and while no agent runs. The state
// alone decides (plan ruling T16, C-14): from startAgent until the agent has
// ended a save is refused, also before the agent has a process group.
func (r *Runner) stateConf(restore bool) (proto.ConfigureRun, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	switch {
	case r.st < stateConfigured:
		return proto.ConfigureRun{}, fmt.Errorf("%w: before a configureRun that worked", ErrRefused)
	case restore && r.st != stateConfigured:
		return proto.ConfigureRun{}, fmt.Errorf("%w: restoreState after startAgent", ErrRefused)
	case !restore && r.st == stateRunning:
		return proto.ConfigureRun{}, fmt.Errorf("%w: collectState while the agent runs", ErrRefused)
	}
	return r.conf, nil
}

// StateAllowed fails with ErrRefused when a restore (restore true) or a save
// may not run now.
func (r *Runner) StateAllowed(restore bool) error {
	_, err := r.stateConf(restore)
	return err
}

// RestoreState is the work of restoreState: it reads the records from src
// and writes them into the guest user's home.
func (r *Runner) RestoreState(src io.Reader) (proto.BulkResult, error) {
	conf, err := r.stateConf(true)
	if err != nil {
		return proto.BulkResult{}, err
	}
	u := conf.GuestUser
	return RestoreAgentState(u.Home, int(u.UID), int(u.GID), conf.Persist, src)
}

// CollectState is the work of collectState: it writes the records of the
// files below the persist entries to dst.
func (r *Runner) CollectState(dst io.Writer) (proto.BulkResult, error) {
	conf, err := r.stateConf(false)
	if err != nil {
		// The host waits for an end or an abort.
		_ = proto.WriteBulkFrame(dst, proto.BulkAbort{})
		return proto.BulkResult{}, err
	}
	u := conf.GuestUser
	return SaveAgentState(u.Home, int(u.UID), conf.Persist, dst)
}

// ErrRestoreWork is wrapped in the error of a restore whose own work on the
// files failed: a file or folder that could not be made, written or given its
// mode, a file and a folder in one place, a record beyond a limit, outside the
// persist entries or sent twice. The stored state cannot be restored as it is
// (plan ruling T18, E-1): the guest answers restoreFailed.
var ErrRestoreWork = errors.New("the restore of the saved state failed")

// ErrStateIncomplete is wrapped in the error of a restore whose stream from
// the host ended before its end frame, carried an abort frame, could not be
// read or was not a valid stream of frames. The stored state may be good
// (plan ruling T18, E-1): the guest answers restoreIncomplete.
var ErrStateIncomplete = errors.New("the saved state from the host was incomplete")

// RestoreAgentState reads one transfer from src and writes its records below
// home, owned by uid and gid. A record that is not below a persist entry, a
// link on the way or in the last place, and anything else the receiver
// refuses stops the restore with an error; what was written before stays.
// Every error wraps ErrRestoreWork or ErrStateIncomplete.
func RestoreAgentState(home string, uid, gid int, persist []string, src io.Reader) (proto.BulkResult, error) {
	res, err := restoreAgentState(home, uid, gid, persist, src)
	if err != nil && !errors.Is(err, ErrRestoreWork) && !errors.Is(err, ErrStateIncomplete) {
		err = fmt.Errorf("%w: %w", ErrStateIncomplete, err)
	}
	return res, err
}

// workFailed marks err as a failure of the restore's own work.
func workFailed(err error) error { return fmt.Errorf("%w: %w", ErrRestoreWork, err) }

// incomplete marks err as a stream from the host that was not whole.
func incomplete(err error) error { return fmt.Errorf("%w: %w", ErrStateIncomplete, err) }

// takeFailed sorts an error of the receiver. A file frame that is valid and
// in its place was refused for what it names: a limit, a path outside the
// persist entries, a path sent before, a record below a file. Those are the
// stored state's own faults. Every other refusal is a frame out of order or
// not valid, or an end frame whose numbers do not match: a stream that was
// not whole.
func takeFailed(recv *proto.BulkReceiver, m proto.BulkFrame, err error) error {
	if f, ok := m.(proto.BulkFile); ok && recv.Current() == nil && f.Validate() == nil {
		return workFailed(err)
	}
	return incomplete(err)
}

func restoreAgentState(home string, uid, gid int, persist []string, src io.Reader) (proto.BulkResult, error) {
	if !strings.HasPrefix(home, "/") {
		return proto.BulkResult{}, workFailed(fmt.Errorf("home %q is not absolute", home))
	}
	root, err := openNoFollowDir(unix.AT_FDCWD, home)
	if err != nil {
		return proto.BulkResult{}, workFailed(fmt.Errorf("open home %s: %w", home, err))
	}
	defer func() { _ = unix.Close(root) }()

	recv := proto.NewBulkReceiver(persist)
	reader := proto.NewBulkReader(src)
	var out *os.File
	var mode uint32
	var path string
	defer func() {
		if out != nil {
			_ = out.Close()
		}
	}()
	for {
		f, err := reader.ReadFrame()
		if errors.Is(err, io.EOF) {
			return proto.BulkResult{}, incomplete(recv.Finish())
		}
		if err != nil {
			return proto.BulkResult{}, incomplete(err)
		}
		m, err := proto.DecodeBulkFrame(f)
		if err != nil {
			return proto.BulkResult{}, incomplete(err)
		}
		if err := recv.Take(m); err != nil {
			return proto.BulkResult{}, takeFailed(recv, m, err)
		}
		switch m := m.(type) {
		case proto.BulkFile:
			out, err = createStateFile(root, m.Path, uid, gid)
			if err != nil {
				return proto.BulkResult{}, workFailed(fmt.Errorf("restore %q: %w", m.Path, err))
			}
			mode, path = uint32(m.Mode)|RestoredFileModeBits, m.Path
		case proto.BulkData:
			if _, err := out.Write(m.Bytes); err != nil {
				return proto.BulkResult{}, workFailed(fmt.Errorf("restore %q: %w", path, err))
			}
		case proto.BulkEnd:
			return recv.Result(), nil
		case proto.BulkAbort:
			return proto.BulkResult{}, incomplete(recv.Finish())
		}
		if out != nil && recv.Current() == nil {
			err := unix.Fchmod(int(out.Fd()), mode)
			if cerr := out.Close(); err == nil {
				err = cerr
			}
			out = nil
			if err != nil {
				return proto.BulkResult{}, workFailed(fmt.Errorf("restore %q: %w", path, err))
			}
		}
	}
}

// createStateFile makes the file rel below root, empty, mode 0600, owned by
// uid and gid, and the folders on the way, mode 0700. A file that is there is
// replaced, not written through. A link, on the way or in the last place, and
// anything that is not a folder on the way or a regular file in the last
// place are refused.
func createStateFile(root int, rel string, uid, gid int) (*os.File, error) {
	parts := strings.Split(rel, "/")
	for _, c := range parts {
		if c == "" || c == "." || c == ".." {
			return nil, fmt.Errorf("component %q is not allowed", c)
		}
	}
	dir := root
	owned := false
	defer func() {
		if owned {
			_ = unix.Close(dir)
		}
	}()
	for _, name := range parts[:len(parts)-1] {
		created := false
		if err := unix.Mkdirat(dir, name, RestoredFolderMode); err == nil {
			created = true
		} else if !errors.Is(err, unix.EEXIST) {
			return nil, err
		}
		next, err := openNoFollowDir(dir, name)
		if err != nil {
			return nil, fmt.Errorf("%s is not a plain folder: %w", name, err)
		}
		if created {
			if err := unix.Fchown(next, uid, gid); err != nil {
				_ = unix.Close(next)
				return nil, err
			}
		}
		if owned {
			_ = unix.Close(dir)
		}
		dir, owned = next, true
	}
	name := parts[len(parts)-1]
	var st unix.Stat_t
	switch err := unix.Fstatat(dir, name, &st, unix.AT_SYMLINK_NOFOLLOW); {
	case err == nil:
		switch st.Mode & unix.S_IFMT {
		case unix.S_IFLNK:
			return nil, errors.New("a link is in the way")
		case unix.S_IFREG:
			if err := unix.Unlinkat(dir, name, 0); err != nil {
				return nil, err
			}
		default:
			return nil, errors.New("something that is not a plain file is in the way")
		}
	case !errors.Is(err, unix.ENOENT):
		return nil, err
	}
	fd, err := unix.Openat(dir, name,
		unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return nil, err
	}
	if err := unix.Fchown(fd, uid, gid); err != nil {
		_ = unix.Close(fd)
		return nil, err
	}
	return os.NewFile(uintptr(fd), name), nil
}

// ErrStateLimit is wrapped in the error of a save beyond a limit of
// proto/bulk.go. The save is refused as a whole.
var ErrStateLimit = errors.New("saved agent state beyond a limit")

// fileKind is what a name below a persist entry is.
type fileKind int

const (
	kindSkip fileKind = iota
	kindFile
	kindFolder
)

// classify sorts a mode: a regular file is sent, a folder is walked, and a
// link, a device, a socket, a pipe and anything else are skipped and counted.
func classify(mode uint32) fileKind {
	switch mode & unix.S_IFMT {
	case unix.S_IFREG:
		return kindFile
	case unix.S_IFDIR:
		return kindFolder
	}
	return kindSkip
}

// sendable reports whether a name can be part of a record's path: valid
// UTF-8 with no control character. A name that is not is skipped and counted.
func sendable(name string) bool {
	return name != "" && name != "." && name != ".." &&
		proto.BulkFile{Path: name, Mode: 0, Size: 0}.Validate() == nil
}

// StateScanDepth is the deepest level below the home a save walks (plan
// ruling T16, C-11). A record's path has at most proto.BulkPathBytes, so no
// file deeper than 512 parts can be sent anyway. A folder deeper than this is
// not opened: it is skipped and counted.
const StateScanDepth = proto.BulkPathBytes / 2

// stateNameBatch is how many names a save reads from a folder at a time, so a
// folder with very many names is not read into memory as a whole.
const stateNameBatch = 256

// stateReadNames reads the next names of a folder. Tests replace it to count
// the names read.
var stateReadNames = func(f *os.File, n int) ([]string, error) { return f.Readdirnames(n) }

// stateGuard is what a file must match to be saved (plan ruling T16, C-10):
// a regular file with one link, owned by the agent, on the home's file
// system. A hard link could carry a file only root may read into the state,
// and a mount below a persist entry is not the agent's own state.
type stateGuard struct {
	uid  uint32
	home unix.Stat_t
}

// onHome reports whether st is on the home's file system.
func (g *stateGuard) onHome(st *unix.Stat_t) bool { return st.Dev == g.home.Dev }

// keep reports whether the file st may be saved.
func (g *stateGuard) keep(st *unix.Stat_t) bool {
	return classify(uint32(st.Mode)) == kindFile && st.Nlink == 1 && st.Uid == g.uid && g.onHome(st)
}

// stateScan is the list of files a save sends, found before the first frame,
// so a save beyond a limit is refused before anything is sent.
type stateScan struct {
	guard   *stateGuard
	files   []string
	total   int64
	skipped int64
}

func (s *stateScan) add(rel string, size int64) error {
	switch {
	case len(rel) > proto.BulkPathBytes:
		return fmt.Errorf("%w: a path of %d bytes, more than %d", ErrStateLimit, len(rel), proto.BulkPathBytes)
	case size > proto.BulkFileBytes:
		return fmt.Errorf("%w: %s is %d bytes, more than %d", ErrStateLimit, rel, size, proto.BulkFileBytes)
	case len(s.files)+1 > proto.BulkFiles:
		return fmt.Errorf("%w: more than %d files", ErrStateLimit, proto.BulkFiles)
	case s.total+size > proto.BulkTotalBytes:
		return fmt.Errorf("%w: more than %d bytes together", ErrStateLimit, proto.BulkTotalBytes)
	}
	s.files = append(s.files, rel)
	s.total += size
	return nil
}

// SaveAgentState writes one transfer to dst: a record for every regular file
// below the persist entries of home, then the end frame. Links, devices,
// sockets, pipes, names a record cannot carry, files with more than one link,
// files not owned by uid, anything on another file system than the home and
// folders deeper than StateScanDepth are skipped and counted. A save beyond a
// limit, or that fails, sends an abort frame instead of the end and returns
// the error.
func SaveAgentState(home string, uid int, persist []string, dst io.Writer) (proto.BulkResult, error) {
	res, err := saveAgentState(home, uid, persist, dst)
	if err != nil {
		_ = proto.WriteBulkFrame(dst, proto.BulkAbort{})
		return proto.BulkResult{}, err
	}
	return res, nil
}

func saveAgentState(home string, uid int, persist []string, dst io.Writer) (proto.BulkResult, error) {
	if !strings.HasPrefix(home, "/") {
		return proto.BulkResult{}, fmt.Errorf("home %q is not absolute", home)
	}
	root, err := openNoFollowDir(unix.AT_FDCWD, home)
	if err != nil {
		return proto.BulkResult{}, fmt.Errorf("open home %s: %w", home, err)
	}
	defer func() { _ = unix.Close(root) }()
	if uid < 0 || uint64(uid) > uint64(^uint32(0)) {
		return proto.BulkResult{}, fmt.Errorf("uid %d is out of range", uid)
	}
	guard := &stateGuard{uid: uint32(uid)}
	if err := unix.Fstat(root, &guard.home); err != nil {
		return proto.BulkResult{}, fmt.Errorf("stat home %s: %w", home, err)
	}

	scan := stateScan{guard: guard}
	for _, entry := range proto.PersistPaths(persist) {
		if err := scan.entry(root, entry); err != nil {
			return proto.BulkResult{}, err
		}
	}
	res := proto.BulkResult{Skipped: scan.skipped}
	buf := make([]byte, proto.BulkPayloadBytes)
	for _, rel := range scan.files {
		sent, size, err := sendStateFile(root, guard, rel, dst, buf, res.Bytes)
		if err != nil {
			return proto.BulkResult{}, err
		}
		if !sent {
			res.Skipped++
			continue
		}
		res.Files++
		res.Bytes += size
	}
	res.Skipped = min(res.Skipped, proto.BulkSkippedMax)
	end := proto.BulkEnd(res)
	if err := proto.WriteBulkFrame(dst, end); err != nil {
		return proto.BulkResult{}, err
	}
	return res, nil
}

// entry scans one persist entry. An entry that is not there holds nothing. A
// link, anything that is not a folder and a folder on another file system on
// the way to it are skipped and counted.
func (s *stateScan) entry(root int, rel string) error {
	parts := strings.Split(rel, "/")
	dir := root
	owned := false
	defer func() {
		if owned {
			_ = unix.Close(dir)
		}
	}()
	for _, name := range parts[:len(parts)-1] {
		next, err := openNoFollowDir(dir, name)
		switch {
		case errors.Is(err, unix.ENOENT):
			return nil
		case errors.Is(err, unix.ELOOP), errors.Is(err, unix.ENOTDIR):
			s.skipped++
			return nil
		case err != nil:
			return err
		}
		if owned {
			_ = unix.Close(dir)
		}
		dir, owned = next, true
		var st unix.Stat_t
		if err := unix.Fstat(dir, &st); err != nil {
			return err
		}
		if !s.guard.onHome(&st) {
			s.skipped++
			return nil
		}
	}
	return s.name(dir, parts[len(parts)-1], rel, len(parts))
}

// name scans one name below the folder dir; rel is its path from the home,
// depth the number of its parts.
func (s *stateScan) name(dir int, name, rel string, depth int) error {
	var st unix.Stat_t
	if err := unix.Fstatat(dir, name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil
		}
		return err
	}
	switch classify(uint32(st.Mode)) {
	case kindFile:
		if s.guard.keep(&st) {
			return s.add(rel, st.Size)
		}
	case kindFolder:
		if depth <= StateScanDepth && s.guard.onHome(&st) {
			return s.folder(dir, name, rel, depth)
		}
	}
	s.skipped++
	return nil
}

// folder scans a folder. It reads the names stateNameBatch at a time and
// scans each batch in byte order, so the scan ends with ErrStateLimit as soon
// as the file limit is passed, before the rest of a large folder is read.
//
// Spec is silent: before plan ruling T16 all names of a folder were sorted.
// Now only the names of one batch are; the order of the records is not part
// of the transfer's format.
func (s *stateScan) folder(parent int, name, rel string, depth int) error {
	fd, err := openNoFollowDir(parent, name)
	if err != nil {
		if errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ENOENT) {
			// It changed since its stat.
			s.skipped++
			return nil
		}
		return err
	}
	f := os.NewFile(uintptr(fd), rel)
	defer func() { _ = f.Close() }()
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return err
	}
	if classify(uint32(st.Mode)) != kindFolder || !s.guard.onHome(&st) {
		// It changed since its stat.
		s.skipped++
		return nil
	}
	for {
		names, err := stateReadNames(f, stateNameBatch)
		if err != nil && !errors.Is(err, io.EOF) {
			return fmt.Errorf("read %s: %w", rel, err)
		}
		slices.Sort(names)
		for _, n := range names {
			if !sendable(n) {
				s.skipped++
				continue
			}
			if err := s.name(fd, n, rel+"/"+n, depth+1); err != nil {
				return err
			}
		}
		if err != nil || len(names) == 0 {
			return nil
		}
	}
}

// sendStateFile sends the record of one file. It reads the size once, after
// the open, and sends exactly that many bytes: what a file grows by while it
// is read is left out, and a file that shrinks fails the save. False when the
// name is no longer a file the guard keeps: it is then skipped. sent is the
// bytes of the records before this one.
func sendStateFile(root int, guard *stateGuard, rel string, dst io.Writer, buf []byte, sent int64) (bool, int64, error) {
	f, err := openStateFile(root, rel)
	if err != nil || f == nil {
		return false, 0, err
	}
	defer func() { _ = f.Close() }()
	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return false, 0, err
	}
	if !guard.keep(&st) {
		return false, 0, nil
	}
	size := st.Size
	switch {
	case size > proto.BulkFileBytes:
		return false, 0, fmt.Errorf("%w: %s is %d bytes, more than %d", ErrStateLimit, rel, size, proto.BulkFileBytes)
	case sent+size > proto.BulkTotalBytes:
		return false, 0, fmt.Errorf("%w: more than %d bytes together", ErrStateLimit, proto.BulkTotalBytes)
	}
	if stateFileOpened != nil {
		stateFileOpened(rel, f)
	}
	record := proto.BulkFile{Path: rel, Mode: int64(st.Mode) & proto.BulkModeMax, Size: size}
	if err := proto.WriteBulkFrame(dst, record); err != nil {
		return false, 0, err
	}
	for left := size; left > 0; {
		n := int(min(left, int64(len(buf))))
		if _, err := io.ReadFull(f, buf[:n]); err != nil {
			if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
				return false, 0, fmt.Errorf("%s became shorter while it was read", rel)
			}
			return false, 0, fmt.Errorf("read %s: %w", rel, err)
		}
		if err := proto.WriteBulkFrame(dst, proto.BulkData{Bytes: buf[:n]}); err != nil {
			return false, 0, err
		}
		left -= int64(n)
	}
	return true, size, nil
}

// openStateFile opens rel below root for reading, following no link. Nil
// with no error when a component is no longer there, is a link or is not a
// folder: the name changed since the scan.
func openStateFile(root int, rel string) (*os.File, error) {
	parts := strings.Split(rel, "/")
	dir := root
	owned := false
	defer func() {
		if owned {
			_ = unix.Close(dir)
		}
	}()
	changed := func(err error) bool {
		return errors.Is(err, unix.ENOENT) || errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR)
	}
	for _, name := range parts[:len(parts)-1] {
		next, err := openNoFollowDir(dir, name)
		if err != nil {
			if changed(err) {
				return nil, nil
			}
			return nil, err
		}
		if owned {
			_ = unix.Close(dir)
		}
		dir, owned = next, true
	}
	// O_NONBLOCK: a pipe put in its place must not stop the save.
	fd, err := unix.Openat(dir, parts[len(parts)-1],
		unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		if changed(err) {
			return nil, nil
		}
		return nil, err
	}
	return os.NewFile(uintptr(fd), rel), nil
}
