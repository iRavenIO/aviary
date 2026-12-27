package browser

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// DecisionFile keeps the host's profile decision of this run across a
// restart of aviary-guest: "off", "restored" or
// "unrestored". It is root's, mode 0600, under /run, so a new boot of the
// VM starts with none. Nothing else settles the path.
const DecisionFile = "/run/aviary-guest/browser-decision"

// The decisions.
const (
	decisionOff        = "off"
	decisionRestored   = "restored"
	decisionUnrestored = "unrestored"
)

// decisionPath is the file of b, or "" when b keeps none (a test that
// names no file).
func (b *Browser) decisionPath() string { return b.cfg.DecisionFile }

// loadDecision takes the decision a guest before this one wrote. A file
// that is not a plain file of this user with mode 0600, or that holds
// anything else, turns the browser off: the guest cannot tell what the host
// said. Called by New, before b is shared.
func (b *Browser) loadDecision() {
	path := b.decisionPath()
	if path == "" {
		return
	}
	st, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return // the first guest of this boot
	}
	d := decisionOff
	if err == nil && st.Mode().IsRegular() && st.Mode().Perm() == 0o600 && ownedBy(st, os.Geteuid()) && st.Size() < 64 {
		if raw, rerr := os.ReadFile(path); rerr == nil {
			switch s := strings.TrimSpace(string(raw)); s {
			case decisionOff, decisionRestored, decisionUnrestored:
				d = s
			}
		}
	}
	switch d {
	case decisionOff:
		b.off = true
		b.restored, b.unrestored = true, true
	case decisionUnrestored:
		b.restored, b.unrestored = true, true
	case decisionRestored:
		b.restored = true
	}
	b.logf("profile: the decision of an earlier guest is kept: %s", d)
	b.profileDone()
}

// saveDecision writes b's decision as it stands, or d when it is not empty.
// Off is never written over. A write that fails is logged: the guest then
// behaves as before this fix.
func (b *Browser) saveDecision(d string) {
	path := b.decisionPath()
	if path == "" {
		return
	}
	b.decisionMu.Lock()
	defer b.decisionMu.Unlock()
	b.mu.Lock()
	switch {
	case b.off:
		d = decisionOff
	case d != "":
	case b.unrestored:
		d = decisionUnrestored
	case b.restored:
		d = decisionRestored
	}
	b.mu.Unlock()
	if d == "" {
		return
	}
	if err := writeDecision(path, d); err != nil {
		b.logf("profile: cannot keep the decision: %v", err)
	}
}

// writeDecision replaces path with d through a new file in its folder.
func writeDecision(path, d string) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp := path + ".new"
	_ = os.Remove(tmp)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return err
	}
	_, werr := f.WriteString(d + "\n")
	cerr := f.Close()
	if err := errors.Join(werr, cerr); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}
