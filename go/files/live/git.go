package live

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha1" //nolint:gosec // it only tells how long the names in an index of Git are
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"slices"
	"strings"
	"time"
)

const (
	// mostIndex is the largest index of Git that is read.
	mostIndex = 256 << 20
	// plainConfig is for a folder of Git that is new on a side.
	plainConfig = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n"
)

// own are the things in a folder `.git` that stay on their side: what can run a program there, and what names a place there.
var own = []string{"config", "config.worktree", "hooks", "modules", "worktrees", "commondir", "gitdir"}

// gitSeen is what the last look found in a folder `.git`.
type gitSeen struct {
	stamps  map[string]stamp
	members map[string]Member
	means   string // of the index
	still   bool
	sent    *Entry
}

// isOwn says whether the thing at p in a folder `.git` stays on its side.
func isOwn(p string) bool {
	first, _, _ := strings.Cut(p, "/")
	return slices.ContainsFunc(own, func(o string) bool { return strings.EqualFold(o, plain(first)) }) ||
		strings.EqualFold(plain(p), "objects/info/alternates") || strings.EqualFold(plain(p), "objects/info/http-alternates") ||
		strings.HasPrefix(strings.ToLower(plain(first)), "fsmonitor--daemon")
}

// plain takes away the characters that some disks do not see in a name.
func plain(name string) string {
	return strings.Map(func(r rune) rune {
		if r >= 0x200b && r <= 0x200f || r >= 0x202a && r <= 0x202e || r >= 0x206a && r <= 0x206f || r == 0xfeff {
			return -1
		}
		return r
	}, name)
}

// isGit says whether a disk may take name for `.git`.
func isGit(name string) bool { return strings.EqualFold(plain(name), git) }

// check says whether m can be a file in a folder `.git` that comes from the other side.
func (m Member) check() error {
	if err := checkPath(m.Path); err != nil {
		return err
	}
	if isOwn(m.Path) || m.Mode > 0o777 || m.Size < 0 || m.Size > MostFile || !isSum(m.Sum) {
		return refuse(NotAllowed, "a folder of Git has a file that is not taken")
	}
	return nil
}

// gitEntry is the entry for a folder `.git` with these files. means stands for the index.
func gitEntry(p string, members []Member, means string) Entry {
	e := Entry{Path: p, Kind: Git}
	h := sha256.New()
	for _, m := range members {
		sum := m.Sum
		if m.Path == "index" {
			sum = means
		} else {
			e.Size += m.Size
		}
		_, _ = fmt.Fprintf(h, "%s\x00%o\x00%s\n", m.Path, m.Mode, sum)
	}
	e.Sum = hex.EncodeToString(h.Sum(nil))
	return e
}

// lookGit takes a folder `.git` into a look, when it was the same at the look before and Git does not work in it.
func (t *Tree) lookGit(ctx context.Context, sub *os.Root, p string, l *Look) error {
	old := t.gits[p]
	now, locked, err := t.readGit(ctx, sub, &old)
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err != nil || locked {
		l.unclear[p] = "Git works in it"
		return nil
	}
	now.still = same3(old.stamps, now.stamps)
	t.gits[p] = now
	members := now.list()
	if len(members) == 0 {
		return nil
	}
	e := gitEntry(p, members, now.means)
	// A folder that was written a moment ago is looked at again, unless it is as it went over last.
	if !now.still && !same(now.sent, &e) {
		l.unclear[p] = "Git works in it"
		return nil
	}
	now.sent = &e
	t.gits[p] = now
	l.Entries[p] = e
	l.Members[p] = members
	return nil
}

func same3(a, b map[string]stamp) bool {
	if len(a) != len(b) {
		return false
	}
	for p, s := range b {
		if a[p] != s {
			return false
		}
	}
	return true
}

func (g gitSeen) list() []Member {
	all := make([]Member, 0, len(g.members))
	for _, m := range g.members {
		all = append(all, m)
	}
	slices.SortFunc(all, func(a, b Member) int { return strings.Compare(a.Path, b.Path) })
	return all
}

// readGit reads all files of a folder `.git` that can go over. locked: Git is at work there.
func (t *Tree) readGit(ctx context.Context, sub *os.Root, old *gitSeen) (g gitSeen, locked bool, err error) {
	g = gitSeen{stamps: map[string]stamp{}, members: map[string]Member{}, sent: old.sent}
	var in func(folder *os.Root, at string) error
	in = func(folder *os.Root, at string) error {
		names, err := namesIn(folder)
		if err != nil {
			return err
		}
		for _, name := range names {
			if err := ctx.Err(); err != nil {
				return err
			}
			p := path.Join(at, name)
			if isOwn(p) || strings.HasPrefix(name, hidden) {
				continue
			}
			info, err := folder.Lstat(name)
			if err != nil {
				return err
			}
			switch {
			case info.IsDir():
				next, err := enter(folder, name)
				if err != nil {
					return err
				}
				err = in(next, p)
				_ = next.Close()
				if err != nil {
					return err
				}
			case !info.Mode().IsRegular():
			case strings.HasSuffix(name, ".lock"), name == "gc.pid":
				locked = true
			case strings.HasPrefix(name, "tmp_obj_"), strings.HasPrefix(name, "tmp_pack_"), strings.HasPrefix(name, "tmp_idx_"):
				// Git writes it just now, or left it behind.
			default:
				if len(g.members) >= mostEntries || checkPath(p) != nil {
					return refuse(NotAllowed, "a folder of Git is too large, or has a name that is not taken")
				}
				s := stampOf(info)
				g.stamps[p] = s
				if m, known := old.members[p]; known && old.still && old.stamps[p] == s {
					g.members[p] = m
				} else {
					sum, size, err := sumOf(folder, name)
					if err != nil {
						return err
					}
					g.members[p] = Member{Path: p, Mode: uint32(info.Mode().Perm()), Size: size, Sum: sum}
				}
				if p == "index" {
					if g.means, err = meaning(folder, name); err != nil {
						return err
					}
				}
			}
		}
		return nil
	}
	err = in(sub, "")
	return g, locked, err
}

// meaning is the sum of what an index of Git says, without the times and numbers of the disk in it. Git writes an index
// anew when somebody only asks for the state, and that is no change.
func meaning(folder *os.Root, name string) (string, error) {
	f, err := openFile(folder, name)
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	b, err := io.ReadAll(io.LimitReader(f, mostIndex+1))
	if err != nil {
		return "", err
	}
	h := sha256.New()
	if !indexMeans(b, h) {
		h.Reset()
		_, _ = h.Write(b)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// indexMeans writes the entries of an index to w. false: it has another form.
func indexMeans(b []byte, w io.Writer) bool {
	const head, times = 12, 24
	if len(b) < head+sha1.Size || len(b) > mostIndex || string(b[:4]) != "DIRC" {
		return false
	}
	version, count := binary.BigEndian.Uint32(b[4:]), binary.BigEndian.Uint32(b[8:])
	if version < 2 || version > 3 {
		return false
	}
	at := head
	for range count {
		// Ten numbers of four bytes, the name of the object with 20 bytes, and the flags.
		if len(b) < at+62 {
			return false
		}
		e := b[at:]
		_, _ = w.Write(e[times:][:4]) // the kind and the rights
		_, _ = w.Write(e[40:60])
		flags, fixed := binary.BigEndian.Uint16(e[60:]), 62
		_, _ = w.Write([]byte{byte(flags >> 12)})
		if flags&0x4000 != 0 {
			if version < 3 || len(e) < 64 {
				return false
			}
			_, _ = w.Write(e[62:64])
			fixed = 64
		}
		end := bytes.IndexByte(e[fixed:], 0)
		if end < 0 {
			return false
		}
		_, _ = w.Write(e[fixed:][:end+1])
		at += (fixed + end + 8) / 8 * 8
	}
	// A split index has its entries in another file.
	for at+8 <= len(b)-sha1.Size {
		if string(b[at:at+4]) == "link" {
			return false
		}
		at += 8 + int(binary.BigEndian.Uint32(b[at+4:]))
	}
	return at == len(b)-sha1.Size
}

// Missing are those of members that the folder `.git` at p does not have yet.
func (t *Tree) Missing(ctx context.Context, p string, members []Member) ([]Member, error) {
	have := map[string]Member{}
	folder, name, err := t.parent(p, true)
	if err != nil {
		return nil, err
	}
	defer func() { _ = folder.Close() }()
	if sub, err := enter(folder, name); err == nil {
		g, _, err := t.readGit(ctx, sub, &gitSeen{})
		_ = sub.Close()
		if err != nil {
			return nil, err
		}
		have = g.members
	} else if !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	var missing []Member
	for _, m := range members {
		if have[m.Path].Sum != m.Sum {
			missing = append(missing, m)
		}
	}
	return missing, nil
}

// OpenMember gives the content of a file in the folder `.git` at p.
func (t *Tree) OpenMember(p string, m Member) (io.ReadCloser, error) {
	folder, name, err := t.parent(p, false)
	if err != nil {
		return nil, err
	}
	for part := range strings.SplitSeq(name+"/"+path.Dir(m.Path), "/") {
		if part == "." {
			continue
		}
		sub, err := enter(folder, part)
		_ = folder.Close()
		if err != nil {
			return nil, err
		}
		folder = sub
	}
	defer func() { _ = folder.Close() }()
	f, err := openFile(folder, path.Base(m.Path))
	if err != nil {
		return nil, err
	}
	return &checked{f: f, left: m.Size, sum: m.Sum}, nil
}

// GitConfig is what the other side may know of the settings of the folder `.git` at p.
func (t *Tree) GitConfig(p string) string {
	r, err := t.openGitFile(p, "config")
	if err != nil {
		return ""
	}
	defer func() { _ = r.Close() }()
	b, err := io.ReadAll(io.LimitReader(r, mostConfig+1))
	if err != nil || len(b) > mostConfig {
		return ""
	}
	return shareable(string(b))
}

func (t *Tree) openGitFile(p, name string) (io.ReadCloser, error) {
	folder, base, err := t.parent(p, false)
	if err != nil {
		return nil, err
	}
	defer func() { _ = folder.Close() }()
	sub, err := enter(folder, base)
	if err != nil {
		return nil, err
	}
	defer func() { _ = sub.Close() }()
	return openFile(sub, name)
}

// PutGit makes the folder `.git` e with these files. was is what the other side expects in its place. content gives a file
// that Missing named. config is for a folder that has no settings yet.
func (t *Tree) PutGit(ctx context.Context, e Entry, was *Entry, members []Member, config string, content func(Member) (io.ReadCloser, error)) error {
	if err := e.check(); err != nil {
		return err
	}
	if e.Kind != Git {
		return refuse(NotAllowed, "%s is no folder of Git", e.Path)
	}
	for i, m := range members {
		if err := m.check(); err != nil {
			return err
		}
		if i > 0 && members[i-1].Path >= m.Path {
			return refuse(NotAllowed, "the files of a folder of Git are in no order")
		}
	}
	folder, name, err := t.parent(e.Path, true)
	if err != nil {
		return err
	}
	defer func() { _ = folder.Close() }()
	made := hidden + rand.Text()
	defer func() { _ = folder.RemoveAll(made) }()
	if err := folder.Mkdir(made, 0o755); err != nil {
		return err
	}
	fresh, err := enter(folder, made)
	if err != nil {
		return err
	}
	defer func() { _ = fresh.Close() }()
	for _, dir := range []string{"objects/info", "objects/pack", "refs/heads", "refs/tags", "hooks"} {
		if err := fresh.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	have, kept := gitSeen{}, map[string]stamp{}
	if old, err := enter(folder, name); err == nil {
		if have, _, err = t.readGit(ctx, old, &gitSeen{}); err == nil {
			err = carry(old, folder, name, made, kept)
		}
		_ = old.Close()
		if err != nil {
			return err
		}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	for _, m := range members {
		if err := ctx.Err(); err != nil {
			return err
		}
		if dir := path.Dir(m.Path); dir != "." {
			if err := fresh.MkdirAll(dir, 0o755); err != nil {
				return err
			}
		}
		// The old file itself is taken, and the old folder is deleted after the exchange.
		if h := have.members[m.Path]; h.Sum == m.Sum && h.Mode == m.Mode && strings.HasPrefix(m.Path, "objects/") {
			if folder.Link(path.Join(name, m.Path), path.Join(made, m.Path)) == nil {
				continue
			}
		}
		r, err := t.memberFrom(e.Path, have, m, content)
		if err != nil {
			return err
		}
		err = write(fresh, m.Path, Entry{Path: m.Path, Kind: File, Mode: m.Mode, Size: m.Size, Sum: m.Sum}, r)
		_ = r.Close()
		if err != nil {
			return err
		}
	}
	if _, err := fresh.Lstat("config"); errors.Is(err, fs.ErrNotExist) {
		text := shareable(config)
		if text == "" {
			text = plainConfig
		}
		if err := fresh.WriteFile("config", []byte(text), 0o644); err != nil {
			return err
		}
	}
	if there, err := t.at(folder, made, e.Path); err != nil || !same(there, &e) {
		return errors.Join(err, refuse(Changed, "what came for %s is not what was named", e.Path))
	}
	return t.place(folder, made, name, e, was, func(old *os.Root) bool {
		now := map[string]stamp{}
		return stamps(old, "", now, false) == nil && same3(kept, now)
	})
}

// memberFrom gives a file that this side has already, or one that comes.
func (t *Tree) memberFrom(p string, have gitSeen, m Member, content func(Member) (io.ReadCloser, error)) (io.ReadCloser, error) {
	if h := have.members[m.Path]; h.Sum == m.Sum {
		return t.OpenMember(p, h)
	}
	return content(m)
}

// carry takes what stays on its side from the old folder `.git` into the new one, and notes the stamps of it.
func carry(old, folder *os.Root, name, made string, kept map[string]stamp) error {
	if err := stamps(old, "", kept, false); err != nil {
		return err
	}
	for p, s := range kept {
		to := path.Join(made, p)
		if err := folder.MkdirAll(path.Dir(to), 0o755); err != nil {
			return err
		}
		var err error
		switch {
		case s.mode.IsDir():
			err = folder.MkdirAll(to, 0o755)
		case s.mode&fs.ModeSymlink != 0:
			var target string
			if target, err = old.Readlink(p); err == nil {
				err = folder.Symlink(target, to)
			}
		case s.mode.IsRegular():
			err = copyFile(folder, path.Join(name, p), to, s)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func copyFile(folder *os.Root, from, to string, s stamp) error {
	in, err := folder.OpenFile(from, os.O_RDONLY, 0)
	if err != nil {
		return err
	}
	defer func() { _ = in.Close() }()
	out, err := folder.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	if err == nil {
		err = out.Chmod(s.mode.Perm())
	}
	err = errors.Join(err, out.Close())
	if err == nil {
		then := time.Unix(0, s.written)
		err = folder.Chtimes(to, then, then)
	}
	return err
}

// stamps lists what stays on its side in a folder `.git`.
func stamps(folder *os.Root, at string, all map[string]stamp, inside bool) error {
	names, err := namesIn(folder)
	if err != nil {
		return err
	}
	for _, name := range names {
		p := path.Join(at, name)
		mine := inside || isOwn(p)
		if !mine && p != "objects" && p != "objects/info" {
			continue
		}
		info, err := folder.Lstat(name)
		if err != nil {
			return err
		}
		if mine {
			s := stampOf(info)
			if info.IsDir() {
				s = stamp{mode: info.Mode()} // its times change with what is in it
			}
			all[p] = s
		}
		if info.IsDir() {
			sub, err := enter(folder, name)
			if err != nil {
				return err
			}
			err = stamps(sub, p, all, mine)
			_ = sub.Close()
			if err != nil {
				return err
			}
		}
	}
	return nil
}
