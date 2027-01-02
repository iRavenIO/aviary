package run

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// gitRoot and its owner are where /etc/gitconfig is. Tests change them, so
// they never touch the real file.
var (
	gitRoot = "/etc"
	gitUID  = 0
	gitGID  = 0
)

const (
	gitConfigName = "gitconfig"
	// gitConfigBytes is the largest system git configuration that is edited.
	gitConfigBytes = 1 << 20
	// gitHubSection with gitHubLines is the rewrite. Images
	// built before protocol 17 carry exactly these lines.
	gitHubSection = `[url "https://github.com/"]`
)

var gitHubLines = []string{"insteadOf = git@github.com:", "insteadOf = ssh://git@github.com/"}

// setGitHTTPS makes etc/gitconfig rewrite GitHub's SSH remotes to HTTPS, or
// not. The rest of the file stays; a file with nothing left is removed.
//
// The file is on the VM's disk, which root in an earlier run could change: a
// link or another special file at the path is never read or written through,
// it is replaced or removed. etc must be a folder that only its owner writes.
func setGitHTTPS(etc string, uid, gid int, on bool) error {
	dir, err := openNoFollowDir(unix.AT_FDCWD, etc)
	if err != nil {
		return fmt.Errorf("open %s: %w", etc, err)
	}
	defer func() { _ = unix.Close(dir) }()
	if err := checkSystemFolder(dir, uid); err != nil {
		return fmt.Errorf("%s: %w", etc, err)
	}
	old, exists, err := readGitConfig(dir)
	if err != nil {
		return err
	}
	text := withoutGitHubRewrite(old)
	if on {
		if text != "" && !strings.HasSuffix(text, "\n") {
			text += "\n"
		}
		text += gitHubSection + "\n\t" + strings.Join(gitHubLines, "\n\t") + "\n"
	}
	if text == "" {
		if !exists {
			return nil
		}
		return unix.Unlinkat(dir, gitConfigName, 0)
	}
	return replaceSystemFile(dir, gitConfigName, uid, gid, 0o644, []byte(text))
}

// signSection makes git sign with SSH, when it signs, and take the key that the socket of the run shows.
const signSection = "[gpg]\n\tformat = ssh\n[gpg \"ssh\"]\n\tdefaultKeyCommand = ssh-add -L\n"

// SignGitOverSSH writes the settings of git for the whole system, with how a commit is signed, to a new file: in a pod those of the
// image cannot be changed, and GIT_CONFIG_SYSTEM names the file to git. Whether a commit is signed stays with the person and the
// program. The image sends the SSH addresses of GitHub over HTTPS; that ends here.
func SignGitOverSSH(path string) error {
	dir, err := openNoFollowDir(unix.AT_FDCWD, gitRoot)
	if err != nil {
		return fmt.Errorf("open %s: %w", gitRoot, err)
	}
	defer func() { _ = unix.Close(dir) }()
	if err := checkSystemFolder(dir, gitUID); err != nil {
		return fmt.Errorf("%s: %w", gitRoot, err)
	}
	text, _, err := readGitConfig(dir)
	if err != nil {
		return err
	}
	text = withoutGitHubRewrite(text) // with a key, SSH stays SSH
	if text != "" && !strings.HasSuffix(text, "\n") {
		text += "\n"
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	_, err = f.WriteString(text + signSection)
	return errors.Join(err, f.Chmod(0o644), f.Close())
}

// readGitConfig returns the content of a plain file. A link, a pipe or a
// device exists but is not plain and has no content here.
func readGitConfig(dir int) (text string, exists bool, err error) {
	var st unix.Stat_t
	if err := unix.Fstatat(dir, gitConfigName, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return "", false, nil
		}
		return "", false, err
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
	case unix.S_IFDIR:
		return "", true, errors.New("gitconfig is a folder")
	default:
		return "", true, nil
	}
	fd, err := unix.Openat(dir, gitConfigName,
		unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return "", true, err
	}
	file := os.NewFile(uintptr(fd), gitConfigName)
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, gitConfigBytes+1))
	if err != nil {
		return "", true, err
	}
	if len(data) > gitConfigBytes {
		return "", true, fmt.Errorf("gitconfig is larger than %d bytes", gitConfigBytes)
	}
	return string(data), true, nil
}

// withoutGitHubRewrite drops the lines of the rewrite from their section, and
// the section's header when nothing else is in it.
func withoutGitHubRewrite(text string) string {
	var out, section strings.Builder
	header, kept, dropped := "", false, false
	flush := func() {
		if header != "" && (kept || !dropped) {
			out.WriteString(header)
			out.WriteString(section.String())
		}
		header, kept, dropped = "", false, false
		section.Reset()
	}
	for _, line := range strings.SplitAfter(text, "\n") {
		trimmed := strings.TrimSpace(line)
		switch {
		case strings.HasPrefix(trimmed, "["):
			flush()
			if trimmed == gitHubSection {
				header = line
				continue
			}
		case header != "":
			if trimmed == gitHubLines[0] || trimmed == gitHubLines[1] {
				dropped = true
				continue
			}
			section.WriteString(line)
			kept = kept || trimmed != ""
			continue
		}
		out.WriteString(line)
	}
	flush()
	return out.String()
}
