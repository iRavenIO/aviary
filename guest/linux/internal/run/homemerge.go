package run

import (
	"errors"
	"fmt"
	"io"
	"log"
	"os"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"golang.org/x/sys/unix"
)

// mergedHomeData returns what to write at path in dir (name is its last part), given the host's data,
// and false when the file is to be left alone. A file with a rule is joined with what is
// there: its keys or its marked part are set and the rest stays. A file that is there and cannot be
// joined, or is too large, is left as it is, with one log line.
func mergedHomeData(rule *agentform.HomeFile, dir int, name, path string, data []byte) ([]byte, bool) {
	if rule == nil {
		return data, true
	}
	old, err := readHomeFile(dir, name, rule.Limit())
	if err == nil && old != nil {
		data, err = rule.OnDisk(old, data)
	}
	if err != nil {
		log.Printf("home file %q: not merged, left as it is: %v", path, err)
		return nil, false
	}
	return data, true
}

// readHomeFile reads a plain file below dir; nil with no error when it is not there. It
// fails when the file is not a regular file or holds more than limit bytes.
func readHomeFile(dir int, name string, limit int64) ([]byte, error) {
	fd, err := unix.Openat(dir, name,
		unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if errors.Is(err, unix.ENOENT) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), name)
	defer func() { _ = f.Close() }()
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return nil, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		return nil, errors.New("not a regular file")
	}
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("larger than %d bytes", limit)
	}
	if data == nil {
		data = []byte{}
	}
	return data, nil
}
