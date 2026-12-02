package tree

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"strings"
	"syscall"
)

// Type is the type of one entry, read with lstat.
type Type uint8

// Entry types. A Special is a FIFO, socket or device.
const (
	Absent Type = iota
	Regular
	Dir
	Symlink
	Special
)

// Info is what lstat says about one entry. Nothing in it comes from following a link.
type Info struct {
	Type  Type
	Size  int64
	Mode  uint32 // permission bits, 07777
	Fmt   uint32 // S_IFMT bits
	Mtime int64  // nanoseconds
	Dev   uint64
	Ino   uint64
	Rdev  uint64
}

// ErrChanged means an entry changed between lstat and open. The trees are frozen clones, so
// this is either an attack or a broken checkpoint; the whole run fails.
var ErrChanged = errors.New("an entry changed while it was read")

// MaxContentBytes is the largest file read into memory for content checks and text diffs
// (spec 9.6: 50 MB). Spec is silent on MB: 50 MiB.
const MaxContentBytes = 50 << 20

const openFlags = os.O_RDONLY | syscall.O_NOFOLLOW | syscall.O_NONBLOCK | syscall.O_CLOEXEC

func infoOf(fi fs.FileInfo) (Info, error) {
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return Info{}, errors.New("no stat data")
	}
	in := Info{
		Size:  st.Size,
		Mode:  uint32(st.Mode) & 0o7777,
		Fmt:   uint32(st.Mode) & syscall.S_IFMT,
		Mtime: st.Mtimespec.Sec*1_000_000_000 + st.Mtimespec.Nsec,
		Dev:   uint64(st.Dev),
		Ino:   st.Ino,
		Rdev:  uint64(st.Rdev),
	}
	switch in.Fmt {
	case syscall.S_IFREG:
		in.Type = Regular
	case syscall.S_IFDIR:
		in.Type = Dir
	case syscall.S_IFLNK:
		in.Type = Symlink
	default:
		in.Type = Special
	}
	return in, nil
}

// Lstat reads one entry without following it. The root confines every lookup to the tree.
func Lstat(root *os.Root, rel string) (Info, error) {
	fi, err := root.Lstat(rel)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
			return Info{Type: Absent}, nil
		}
		return Info{}, err
	}
	return infoOf(fi)
}

// LstatPath reads one entry after checking that every folder above it is a real folder and
// not a link, so no part of the path is followed. A part that is not a folder gives Absent.
func LstatPath(root *os.Root, rel string) (Info, error) {
	parts := strings.Split(rel, "/")
	for i := 1; i < len(parts); i++ {
		in, err := Lstat(root, strings.Join(parts[:i], "/"))
		if err != nil {
			return Info{}, err
		}
		if in.Type != Dir {
			return Info{Type: Absent}, nil
		}
	}
	return Lstat(root, rel)
}

// openRegular opens a file that lstat found regular, without following a link and without
// blocking, and checks with fstat that it is the same regular file.
func openRegular(root *os.Root, rel string, want Info) (*os.File, error) {
	f, err := root.OpenFile(rel, openFlags, 0)
	if err != nil {
		return nil, fmt.Errorf("%w: open: %v", ErrChanged, err)
	}
	fi, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	got, err := infoOf(fi)
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	if got.Type != Regular || got.Dev != want.Dev || got.Ino != want.Ino || got.Size != want.Size {
		_ = f.Close()
		return nil, ErrChanged
	}
	return f, nil
}

// ReadRegular hashes a regular file with SHA-256. When the file holds at most maxContent
// bytes its content is returned too; otherwise content is nil.
func ReadRegular(root *os.Root, rel string, want Info, maxContent int64) (string, []byte, error) {
	f, err := openRegular(root, rel, want)
	if err != nil {
		return "", nil, err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	var content []byte
	var n int64
	if want.Size <= maxContent {
		content = make([]byte, want.Size)
		read, err := io.ReadFull(f, content)
		if err != nil {
			return "", nil, fmt.Errorf("%w: short read: %v", ErrChanged, err)
		}
		h.Write(content)
		n = int64(read)
	} else {
		n, err = io.Copy(h, io.LimitReader(f, want.Size))
		if err != nil {
			return "", nil, err
		}
	}
	if n != want.Size {
		return "", nil, ErrChanged
	}
	var one [1]byte
	if extra, _ := f.Read(one[:]); extra != 0 {
		return "", nil, ErrChanged
	}
	return hex.EncodeToString(h.Sum(nil)), content, nil
}

// readSmall reads a regular file of at most max bytes; a larger file gives (nil, false).
func readSmall(root *os.Root, rel string, want Info, max int64) ([]byte, bool, error) {
	if want.Size > max {
		return nil, false, nil
	}
	_, content, err := ReadRegular(root, rel, want, max)
	if err != nil {
		return nil, false, err
	}
	return content, true, nil
}
