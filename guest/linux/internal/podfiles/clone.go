//go:build unix

package podfiles

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/files/exclude"
	"github.com/iRavenIO/aviary/go/link"
	"golang.org/x/sys/unix"
)

const (
	gitProgram = "/usr/bin/git"
	cloneTime  = 30 * time.Minute
	// Above these no list of excluded files is sent.
	mostExcluded      = 10_000
	mostExcludedBytes = 1 << 20
	mostNames         = 256 << 20
)

// gitEnv is all that git gets. No file of the machine configures it: the only configuration it reads is the
// one that "git init" wrote a moment ago, and a repository cannot send another.
var gitEnv = []string{
	"PATH=/usr/bin:/bin", "HOME=/nonexistent", "LC_ALL=C",
	"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_SYSTEM=/dev/null", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_ATTR_NOSYSTEM=1",
	"GIT_ALLOW_PROTOCOL=https", "GIT_PROTOCOL_FROM_USER=0",
	"GIT_TERMINAL_PROMPT=0", "GIT_ASKPASS=/bin/false", "SSH_ASKPASS=/bin/false", "GIT_SSH_COMMAND=/bin/false",
	"GIT_NO_LAZY_FETCH=1", "GIT_NO_REPLACE_OBJECTS=1", "GIT_LFS_SKIP_SMUDGE=1",
}

// gitOff switches off, once more and by name, each thing that starts a program or goes to another address.
// These win over every file.
var gitOff = []string{
	"-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.sshCommand=/bin/false",
	"-c", "core.askPass=/bin/false", "-c", "core.editor=/bin/false", "-c", "core.pager=cat",
	"-c", "credential.helper=", "-c", "credential.interactive=false",
	"-c", "protocol.allow=never", "-c", "protocol.https.allow=always",
	"-c", "http.followRedirects=false", "-c", "http.sslVerify=true", "-c", "transfer.bundleURI=false",
	"-c", "submodule.recurse=false", "-c", "fetch.recurseSubmodules=false",
	"-c", "gc.auto=0", "-c", "maintenance.auto=false",
	"-c", "core.protectHFS=true", "-c", "core.protectNTFS=true",
	"-c", "advice.detachedHead=false",
}

// git runs one command of git in the working folder of this process.
func git(ctx context.Context, more []string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, gitProgram, append(append(append([]string{}, gitOff...), more...), args...)...)
	cmd.Env = gitEnv
	out := &capped{most: mostNames}
	errOut := &capped{most: 4096}
	cmd.Stdout, cmd.Stderr = out, errOut
	cmd.WaitDelay = time.Second
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return nil, fail(link.FailedOther, "git was ended: it took too long, or nobody waits for it")
		}
		// The text can come from the server. It is for a person, and the keeper takes it as the program's.
		return nil, fail(link.FailedOther, "git %s: %s", args[0], strings.TrimSpace(errOut.b.String()))
	}
	if out.over {
		return nil, link.ErrTooLarge
	}
	return out.b.Bytes(), nil
}

// capped keeps the start of what is written.
type capped struct {
	b    bytes.Buffer
	most int
	over bool
}

func (c *capped) Write(p []byte) (int, error) {
	if room := c.most - c.b.Len(); len(p) > room {
		c.over = true
		c.b.Write(p[:room])
		return len(p), nil
	}
	return c.b.Write(p)
}

// clone answers a Clone. The process works in the folder from here on. When it fails, or ctx ends, it removes what
// it made and nothing else: the folder was empty, and nothing but a clone writes there at this time. more is for
// the test, whose server has a certificate of its own.
func clone(ctx context.Context, m link.Clone, out io.Writer, more []string) error {
	x, err := exclude.New(m.Exclude)
	if err != nil {
		return fail(link.FailedRefused, "an exclude pattern that cannot be read")
	}
	there := existing(m.Path)
	root, err := openFolder(m.Path, true)
	if err != nil {
		removeMade(m.Path, there)
		return err
	}
	defer root.close()
	if names, err := root.f.Readdirnames(1); len(names) > 0 || err != nil && !errors.Is(err, io.EOF) {
		return fail(link.FailedRefused, "the folder for the clone is not empty")
	}
	if err := unix.Fchdir(root.fd()); err != nil {
		return err
	}
	if err := cloneHere(ctx, m, root, x, out, more); err != nil {
		root.empty()
		removeMade(m.Path, there)
		return err
	}
	return nil
}

// existing says how many folders on the way to path are there.
func existing(path string) int {
	parts := split(path)
	for n := len(parts); n > 0; n-- {
		if at, err := openFolder(strings.Join(parts[:n], "/"), false); err == nil {
			at.close()
			return n
		}
	}
	return 0
}

// removeMade removes the folders on the way to path that were made after the first ones, if nothing is in them.
func removeMade(path string, first int) {
	parts := split(path)
	for n := len(parts); n > first; n-- {
		above, err := openFolder(strings.Join(parts[:n-1], "/"), false)
		if err != nil {
			continue
		}
		_ = unix.Unlinkat(above.fd(), parts[n-1], unix.AT_REMOVEDIR)
		above.close()
	}
}

// empty removes everything in d, which is the folder that this process works in. A program that git started can
// live a moment longer than git and still write, so it looks again.
func (d folder) empty() {
	for range 20 {
		here, err := openAt(d.fd(), ".", unix.O_RDONLY|unix.O_DIRECTORY, 0)
		if err != nil {
			return
		}
		names, _ := here.Readdirnames(-1)
		_ = here.Close()
		for _, name := range names {
			_ = os.RemoveAll("./" + name) // follows no link
		}
		time.Sleep(50 * time.Millisecond)
		if len(names) == 0 {
			return
		}
	}
}

func cloneHere(ctx context.Context, m link.Clone, root folder, x exclude.List, out io.Writer, more []string) error {
	ctx, cancel := context.WithTimeout(ctx, cloneTime)
	defer cancel()
	// Git works in no folder of another user unless it is named, and the volume of a pod belongs to root. It is
	// safe here: the folder was empty, so all that git reads in it is its own.
	more = append([]string{"-c", "safe.directory=/" + strings.Join(split(m.Path), "/")}, more...)
	run := func(args ...string) (string, error) {
		b, err := git(ctx, more, args...)
		return strings.TrimSpace(string(b)), err
	}

	format := "sha1"
	if len(m.Commit) == 64 {
		format = "sha256"
	}
	if _, err := run("init", "--quiet", "--template=", "--object-format="+format); err != nil {
		return err
	}
	if _, err := run("remote", "add", "origin", m.URL); err != nil {
		return err
	}
	want := m.Ref
	switch {
	case want == "" && m.Commit != "":
		want = m.Commit
	case want == "":
		want = "HEAD"
	}
	fetch := []string{"fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "--no-auto-maintenance"}
	if m.Depth > 0 {
		fetch = append(fetch, "--depth="+strconv.Itoa(m.Depth))
	}
	if _, err := run(append(fetch, "--", m.URL, want)...); err != nil {
		return err
	}
	// Git computes the name of each object from its bytes, so a server cannot give another commit under a hash.
	commit, err := run("rev-parse", "--verify", "--end-of-options", "FETCH_HEAD^{commit}")
	if err != nil {
		return err
	}
	if m.Commit != "" && commit != m.Commit {
		return fail(link.FailedRefused, "the server has another commit there: %s", commit)
	}
	if _, err := run("checkout", "--quiet", "--no-recurse-submodules", "--detach", commit); err != nil {
		return err
	}
	return tellExcluded(ctx, root, x, commit, out, more)
}

func tellExcluded(ctx context.Context, root folder, x exclude.List, commit string, out io.Writer, more []string) error {
	names, err := git(ctx, more, "ls-files", "-z")
	if err != nil {
		return err
	}
	t := link.NewTree(0)
	count, size := 0, 0
	for name := range strings.SplitSeq(string(names), "\x00") {
		if name == "" {
			continue
		}
		why := x.Reason(name, func() (io.ReadCloser, error) { return root.openFile(name) })
		if why == "" {
			continue
		}
		count++
		if size += len(name); count <= mostExcluded && size <= mostExcludedBytes {
			if err := t.Note(name, why); err != nil {
				return err
			}
		}
	}
	none := count > mostExcluded || size > mostExcludedBytes
	if !none {
		if err := t.SendList(out); err != nil {
			return err
		}
	}
	return link.WriteMessage(out, link.Cloned{Commit: commit, Excluded: count, NoList: none})
}
