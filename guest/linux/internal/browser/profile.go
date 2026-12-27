package browser

import (
	"archive/tar"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// Limits of a profile restore. 2 GiB and 200000 entries.
const (
	ProfileBytes   = 2 << 30
	ProfileEntries = 200_000
)

// profileBytes is ProfileBytes; tests lower it.
var profileBytes int64 = ProfileBytes

// ProfileWait is how long an agent's first request waits for the host's
// profile restore. 2 minutes. After it Chromium
// starts with an empty profile and the save at run stop is refused, so the
// stored profile is kept.
const ProfileWait = 2 * time.Minute

// OffMessage is what an agent gets when the host turned the browser off for
// the run: the sign-ins could not be set up on the Mac, so
// Chromium would see real cookie values.
const OffMessage = "The browser is off for this run: Aviary could not set up its sign-ins on the Mac. Start a new run to use the browser."

// isOff reports whether the host turned the browser off for this run.
func (b *Browser) isOff() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.off
}

// turnOff takes browserProfile "off": Chromium never starts in this run,
// agents get OffMessage, and a save at stop is refused, so the stored
// profile is kept.
func (b *Browser) turnOff() {
	b.mu.Lock()
	b.off = true
	b.restored, b.unrestored = true, true
	b.mu.Unlock()
	b.logf("profile: the host turned the browser off for this run")
	b.saveDecision("")
	b.profileDone()
	// Nothing of a profile stays on the VM's disk. A
	// Chromium that already ran keeps its folder until the save is refused
	// and the run ends; one that never started has nothing to lose.
	b.startMu.Lock()
	defer b.startMu.Unlock()
	b.mu.Lock()
	started := b.gen > 0
	b.mu.Unlock()
	if !started {
		if err := os.RemoveAll(b.cfg.ProfileDir); err != nil {
			b.logf("profile: cannot remove the folder: %v", err)
		}
	}
}

// profileDone lets agents start Chromium: the restore ran, or the host
// showed it sends none (its first browserWatch, action or save).
func (b *Browser) profileDone() { b.readyOnce.Do(func() { close(b.ready) }) }

// waitProfile holds an agent request until profileDone, up to ProfileWait.
// It reports false when ctx ended first.
func (b *Browser) waitProfile(ctx context.Context) bool {
	select {
	case <-b.ready:
		return true
	default:
	}
	late := make(chan struct{})
	t := b.clock.AfterFunc(ProfileWait, func() { close(late) })
	defer t.Stop()
	select {
	case <-b.ready:
		return true
	case <-late:
		b.mu.Lock()
		late := !b.restored
		if late {
			b.restored, b.unrestored = true, true
			b.logf("profile: no restore came; the stored profile will be kept")
		}
		b.mu.Unlock()
		if late {
			b.saveDecision("")
		}
		b.profileDone()
		return true
	case <-ctx.Done():
		return false
	}
}

// restoreProfile writes the profile the host sends on the bulk port into
// the profile folder, once, and only before Chromium first starts.
// It holds startMu, so Chromium cannot start while it runs. A restore that
// fails leaves the folder empty: Chromium then starts with a new profile.
func (b *Browser) restoreProfile(ctx context.Context) (int64, error) {
	defer b.profileDone()
	b.startMu.Lock()
	defer b.startMu.Unlock()
	b.mu.Lock()
	started, again, transfer, drop := b.gen > 0 || b.ended, b.restored, b.run.Transfer, b.run.Drop
	b.restored = true
	if started && !again {
		b.unrestored = true
	}
	b.mu.Unlock()
	if (started || again) && drop != nil {
		drop()
	}
	if !again {
		// A guest that restarts during the restore finds a half profile:
		// it must not be saved over the stored one.
		b.saveDecision(decisionUnrestored)
	}
	switch {
	case started:
		return 0, errors.New("the profile is restored only before the browser starts")
	case again:
		return 0, errors.New("the profile was restored before")
	case transfer == nil:
		return 0, errors.New("the profile transfer is not available")
	}
	uid, gid, err := b.cfg.ProfileOwner()
	if err != nil {
		return 0, err
	}
	dir := b.cfg.ProfileDir
	if err := emptyProfile(dir, uid, gid); err != nil {
		return 0, err
	}
	var n int64
	err = transfer(ctx, func(rw io.ReadWriter) error {
		c := &countingRW{rw: rw}
		defer func() { n = c.n }()
		return UnpackProfile(c, dir, uid, gid)
	})
	if err != nil {
		b.mu.Lock()
		b.unrestored = true // a half profile must not replace the stored one
		b.mu.Unlock()
		if cerr := emptyProfile(dir, uid, gid); cerr != nil {
			b.logf("profile: cannot empty the folder: %v", cerr)
		}
		return n, fmt.Errorf("profile restore: %w", err)
	}
	b.logf("profile restored")
	b.saveDecision(decisionRestored)
	return n, nil
}

// saveProfile stops Chromium, so its files are whole, and sends the profile
// on the bulk port. Chromium starts again on the next use.
func (b *Browser) saveProfile(ctx context.Context) (int64, error) {
	b.profileDone()
	b.startMu.Lock()
	defer b.startMu.Unlock()
	b.mu.Lock()
	transfer, drop := b.run.Transfer, b.run.Drop
	if transfer == nil {
		b.mu.Unlock()
		return 0, errors.New("the profile transfer is not available")
	}
	if b.unrestored {
		b.mu.Unlock()
		if drop != nil {
			drop()
		}
		return 0, errors.New("the browser ran without the stored profile; it is kept, not saved over")
	}
	b.mu.Unlock()
	// Chromium closes cleanly first, so the cookie store is on disk before
	// it is packed.
	b.shutdown()
	b.mu.Lock()
	b.pipe = nil
	b.mu.Unlock()
	dir := b.cfg.ProfileDir
	st, err := os.Lstat(dir)
	if errors.Is(err, fs.ErrNotExist) {
		// A browser that never started sends an empty tar.
		var n int64
		err := transfer(ctx, func(rw io.ReadWriter) error {
			c := &countingRW{rw: rw}
			defer func() { n = c.n }()
			return tar.NewWriter(c).Close()
		})
		return n, err
	}
	// Root never packs through a link put in place of the folder.
	uid, gid, oerr := b.cfg.ProfileOwner()
	if err != nil || oerr != nil || !st.IsDir() || !ownedBy(st, uid) {
		if drop != nil {
			drop()
		}
		return 0, errors.New("profile save: the profile folder is not a folder of the user browser")
	}
	var n int64
	if err := transfer(ctx, func(rw io.ReadWriter) error {
		c := &countingRW{rw: rw}
		defer func() { n = c.n }()
		return PackProfile(dir, c)
	}); err != nil {
		return n, fmt.Errorf("profile save: %w", err)
	}
	b.logf("profile saved")
	// The sent profile leaves the VM's disk, so a kept VM
	// image holds no plain copy. A later start gets an empty profile whose
	// save is refused, so it never replaces the one just sent.
	b.mu.Lock()
	b.unrestored = true
	b.mu.Unlock()
	b.saveDecision("")
	if err := emptyProfile(dir, uid, gid); err != nil {
		b.logf("profile: cannot empty the folder after the save: %v", err)
	}
	return n, nil
}

// ownedBy tells whether st belongs to uid; -1 accepts any owner (tests).
func ownedBy(st fs.FileInfo, uid int) bool {
	if uid < 0 {
		return true
	}
	s, ok := st.Sys().(*syscall.Stat_t)
	return ok && int(s.Uid) == uid
}

// emptyProfile makes dir an empty folder owned by uid and gid, mode 0700.
// Nothing below it is followed: RemoveAll does not follow links.
func emptyProfile(dir string, uid, gid int) error {
	if err := os.RemoveAll(dir); err != nil {
		return err
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		return err
	}
	if uid >= 0 || gid >= 0 {
		return os.Lchown(dir, uid, gid)
	}
	return nil
}

// keptParts are the only profile parts saved and restored:
// sign-ins and site storage, never
// extensions, preferences or anything else.
var keptParts = []string{"Default/Local Storage", "Default/IndexedDB", "Default/Session Storage"}

// kept reports whether a profile path (slash-separated, relative) is one of
// the allow-listed parts or inside one.
func kept(rel string) bool {
	if rel == "Default/Cookies" {
		return true
	}
	for _, p := range keptParts {
		if rel == p || strings.HasPrefix(rel, p+"/") {
			return true
		}
	}
	return false
}

// keptDir reports whether a folder is kept or leads to a kept part.
func keptDir(rel string) bool { return rel == "Default" || kept(rel) }

// skipped reports whether a profile path (slash-separated, relative) is a
// cache that is not saved.
func skipped(rel string) bool {
	switch path.Base(rel) {
	case "Cache", "Code Cache", "GPUCache":
		return true
	}
	return rel == "Service Worker/CacheStorage" || strings.HasSuffix(rel, "/Service Worker/CacheStorage")
}

// PackProfile writes the allow-listed parts of the profile folder dir as a
// tar to w, without the caches. Only folders and regular files go in; links, sockets and
// Chromium's Singleton files are left out.
func PackProfile(dir string, w io.Writer) error {
	tw := tar.NewWriter(w)
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer func() { _ = root.Close() }()
	err = fs.WalkDir(root.FS(), ".", func(rel string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		if skipped(rel) || strings.HasPrefix(path.Base(rel), "Singleton") ||
			(d.IsDir() && !keptDir(rel)) || (!d.IsDir() && !kept(rel)) {
			if d.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		switch {
		case d.IsDir():
			return tw.WriteHeader(&tar.Header{Typeflag: tar.TypeDir, Name: rel + "/", Mode: 0o700})
		case d.Type().IsRegular():
			return packFile(root, tw, rel)
		}
		return nil
	})
	if err != nil {
		return err
	}
	return tw.Close()
}

func packFile(root *os.Root, tw *tar.Writer, rel string) error {
	// No FIFO holds the save, no link is followed.
	f, err := root.OpenFile(rel, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() {
		return nil
	}
	if err := tw.WriteHeader(&tar.Header{Typeflag: tar.TypeReg, Name: rel, Mode: 0o600, Size: st.Size(),
		ModTime: st.ModTime()}); err != nil {
		return err
	}
	_, err = io.CopyN(tw, f, st.Size())
	return err
}

// UnpackProfile writes a profile tar into the empty folder dir before
// Chromium starts. The tar comes from the host: an entry that is not a
// folder or a regular file, a name that is absolute, holds "..", or leads
// out of dir, a cache, and a tar over ProfileBytes or ProfileEntries are
// refused. Every entry is made through an os.Root, so no link can lead out
// of dir. uid and gid own what is made; -1 leaves the owner.
func UnpackProfile(r io.Reader, dir string, uid, gid int) error {
	root, err := os.OpenRoot(dir)
	if err != nil {
		return err
	}
	defer func() { _ = root.Close() }()
	tr := tar.NewReader(r)
	var total int64
	for n := 0; ; n++ {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if n >= ProfileEntries {
			return errors.New("browser: the profile has too many entries")
		}
		name, ok := cleanEntry(h.Name)
		if !ok {
			return fmt.Errorf("browser: the profile entry %q is refused", h.Name)
		}
		if skipped(name) || (h.Typeflag == tar.TypeDir && !keptDir(name)) ||
			(h.Typeflag == tar.TypeReg && !kept(name)) {
			// Only the allow-listed parts are restored.
			continue
		}
		switch h.Typeflag {
		case tar.TypeDir:
			if err := mkdirOwned(root, name, uid, gid); err != nil {
				return err
			}
		case tar.TypeReg:
			total += h.Size
			if h.Size < 0 || total > profileBytes {
				return errors.New("browser: the profile is too large")
			}
			if err := mkdirOwned(root, path.Dir(name), uid, gid); err != nil {
				return err
			}
			if err := unpackFile(root, tr, name, h.Size); err != nil {
				return err
			}
		default:
			return fmt.Errorf("browser: the profile entry %q is not a folder or a file", h.Name)
		}
		if uid >= 0 || gid >= 0 {
			if err := root.Lchown(name, uid, gid); err != nil {
				return err
			}
		}
	}
}

// mkdirOwned makes the folder name and its parents in root, each owned by
// uid and gid. A link on the way is not followed out of root.
func mkdirOwned(root *os.Root, name string, uid, gid int) error {
	if name == "." {
		return nil
	}
	cur := ""
	for _, part := range strings.Split(name, "/") {
		cur = path.Join(cur, part)
		err := root.Mkdir(cur, 0o700)
		if errors.Is(err, fs.ErrExist) {
			st, serr := root.Lstat(cur)
			if serr != nil {
				return serr
			}
			if !st.IsDir() {
				return fmt.Errorf("browser: the profile entry %q is not a folder", cur)
			}
			continue
		}
		if err != nil {
			return err
		}
		if uid >= 0 || gid >= 0 {
			if err := root.Lchown(cur, uid, gid); err != nil {
				return err
			}
		}
	}
	return nil
}

func unpackFile(root *os.Root, r io.Reader, name string, size int64) error {
	f, err := root.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = io.CopyN(f, r, size)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// cleanEntry returns a tar name as a clean relative path, or false.
func cleanEntry(name string) (string, bool) {
	name = strings.TrimSuffix(name, "/")
	if name == "" || strings.ContainsRune(name, 0) || strings.HasPrefix(name, "/") || strings.Contains(name, "\\") {
		return "", false
	}
	for _, part := range strings.Split(name, "/") {
		if part == "" || part == "." || part == ".." {
			return "", false
		}
	}
	return filepath.ToSlash(name), true
}

// ProfileMethod is the method of the step that reports a profile transfer's
// result to the host: its detail is "<action> ok <bytes>" or
// "<action> failed: <error>".
const ProfileMethod = "Aviary.profile"

// ProfileResult is the step that reports a profile transfer. The error text
// names no file content.
func ProfileResult(action string, n int64, err error) proto.BrowserEvent {
	detail := fmt.Sprintf("%s ok %d", action, n)
	if err != nil {
		detail = cleanText(fmt.Sprintf("%s failed: %v", action, err), proto.BrowserDetailBytes, false)
	}
	return proto.BrowserEvent{Actor: "agent", Method: ProfileMethod, Detail: detail}
}

// countingRW counts the tar bytes a transfer moves, either way.
type countingRW struct {
	rw io.ReadWriter
	n  int64
}

func (c *countingRW) Read(p []byte) (int, error) {
	n, err := c.rw.Read(p)
	c.n += int64(n)
	return n, err
}

func (c *countingRW) Write(p []byte) (int, error) {
	n, err := c.rw.Write(p)
	c.n += int64(n)
	return n, err
}
