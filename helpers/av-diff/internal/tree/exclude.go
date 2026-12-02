package tree

import (
	"path"
	"strings"

	"gitlab.com/koushamad/aviary/helpers/av-diff/internal/wire"
)

type compiled struct {
	pat       string
	anchored  bool
	keep      bool
	filesOnly bool
	reason    string
}

// excluder matches the daemon's excluded patterns as `Exclusions.matches` does.
type excluder struct{ pats []compiled }

func newExcluder(ps []wire.Pattern) *excluder {
	x := &excluder{}
	for _, p := range ps {
		text := strings.TrimSpace(p.Pattern)
		for strings.HasPrefix(text, "./") {
			text = text[2:]
		}
		text = strings.TrimPrefix(text, "**/")
		text = strings.TrimRight(text, "/")
		anchored := false
		if strings.HasPrefix(text, "/") {
			text = text[1:]
			anchored = true
		}
		if text == "" {
			continue
		}
		if strings.Contains(text, "/") {
			anchored = true
		}
		reason := p.Reason
		if reason == "" {
			reason = "matches the exclude pattern " + p.Pattern
		}
		x.pats = append(x.pats, compiled{
			pat: strings.ToLower(text), anchored: anchored, keep: p.Keep,
			filesOnly: p.FilesOnly, reason: reason,
		})
	}
	return x
}

// match returns the reason an entry is excluded, or "". name is the last part of full.
func (x *excluder) match(name, full string, isDir bool) string {
	lname, lfull := strings.ToLower(name), ""
	reason := ""
	for _, c := range x.pats {
		if c.filesOnly && isDir {
			continue
		}
		target := lname
		if c.anchored {
			if lfull == "" {
				lfull = strings.ToLower(full)
			}
			target = lfull
		}
		if ok, _ := path.Match(c.pat, target); !ok {
			continue
		}
		if c.keep {
			return ""
		}
		if reason == "" {
			reason = c.reason
		}
	}
	return reason
}

// authFileNames hold a registry token when secretfile says so (plan ruling H13).
var authFileNames = map[string]bool{".npmrc": true, ".pypirc": true, ".yarnrc.yml": true}

// maxAuthFileBytes matches the daemon: a larger file counts as holding a token.
const maxAuthFileBytes = 1 << 20

// authFileReason is given for an auth file that holds a token.
const authFileReason = "holds a registry token or password"
