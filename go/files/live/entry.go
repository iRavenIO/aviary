// Package live keeps a folder on a Mac and one in a run the same while both change. The side on the Mac decides
// (docs/adr/0026): Sync is that side, and Serve is the one in the run, which only does what it is asked.
package live

import (
	"errors"
	"fmt"
	"path"
	"strings"
	"unicode/utf8"
)

// The kinds of an entry.
const (
	File   = "file"
	Folder = "folder"
	Link   = "link"
	// Git is a folder `.git` with all that is in it. It goes over as one thing.
	Git = "git"
)

const (
	mostPath  = 1024
	mostName  = 255
	mostLink  = 1024
	mostDepth = 128
	// hidden is the beginning of the names of this package. They are never listed.
	hidden = ".aviary-live-"
	git    = ".git"
)

// Entry is one thing in the folder.
type Entry struct {
	Path string `json:"path"`
	Kind string `json:"kind"`
	// Mode are the rights of a file, as Unix writes them.
	Mode uint32 `json:"mode,omitempty"`
	Size int64  `json:"size,omitempty"`
	// Sum is the SHA-256 of the content. That of Git is the sum over its list.
	Sum    string `json:"sum,omitempty"`
	Target string `json:"target,omitempty"`
}

// same says whether a and b are the same thing at one place. nil: nothing is there.
func same(a, b *Entry) bool {
	if a == nil || b == nil {
		return a == b
	}
	return a.Kind == b.Kind && a.Mode == b.Mode && a.Sum == b.Sum && a.Target == b.Target
}

// Member is one file of a folder `.git`, with its path in there.
type Member struct {
	Path string `json:"path"`
	Mode uint32 `json:"mode"`
	Size int64  `json:"size"`
	Sum  string `json:"sum"`
}

// Refused says why something was not done. The other side goes on.
type Refused struct {
	Code string
	Text string
}

// The codes of Refused.
const (
	// Changed: what is there is not what was expected. The next look finds it.
	Changed = "changed"
	// NotEmpty: a folder still has something in it, such as a file that stays on its side.
	NotEmpty = "not_empty"
	// NotAllowed: the name, the link or the size is none that is taken.
	NotAllowed = "not_allowed"
	// Failed: the disk or the system said no.
	Failed = "failed"
)

func (r *Refused) Error() string { return "live: " + r.Text }

func refuse(code, format string, a ...any) error {
	return &Refused{Code: code, Text: fmt.Sprintf(format, a...)}
}

// codeOf is the code for an error.
func codeOf(err error) string {
	var r *Refused
	if errors.As(err, &r) {
		return r.Code
	}
	return Failed
}

// check says whether an entry that came from the other side has the form of one.
func (e Entry) check() error {
	if err := checkPath(e.Path); err != nil {
		return err
	}
	base := path.Base(e.Path)
	form := false
	switch e.Kind {
	case File:
		form = e.Mode <= 0o777 && e.Size >= 0 && isSum(e.Sum) && e.Target == ""
	case Folder:
		form = e.Mode == 0 && e.Size == 0 && e.Sum == "" && e.Target == ""
	case Link:
		form = e.Mode == 0 && e.Size == 0 && e.Sum == "" && e.Target != "" && len(e.Target) <= mostLink && !strings.ContainsRune(e.Target, 0)
	case Git:
		form = e.Mode == 0 && e.Size >= 0 && isSum(e.Sum) && e.Target == ""
	}
	if !form || (e.Kind == Git) != (base == git && e.Kind != File && e.Kind != Link) {
		return refuse(NotAllowed, "an entry has no form that is known")
	}
	return nil
}

// checkPath says whether p is a path below the folder, written in the one way that is allowed.
func checkPath(p string) error {
	parts := strings.Split(p, "/")
	if p == "" || len(p) > mostPath || len(parts) > mostDepth || !utf8.ValidString(p) || strings.ContainsRune(p, 0) {
		return refuse(NotAllowed, "a path is empty, too long or no text")
	}
	for i, name := range parts {
		switch {
		case name == "" || name == "." || name == ".." || len(name) > mostName || strings.HasPrefix(name, hidden):
			return refuse(NotAllowed, "a path has a name that is not allowed")
		case isGit(name) && (name != git || i != len(parts)-1):
			return refuse(NotAllowed, "a path leads into a folder of Git")
		}
	}
	return nil
}

func isSum(s string) bool {
	return len(s) == 64 && strings.Trim(s, "0123456789abcdef") == ""
}

// leadsOut says whether a link at p with this target can lead out of the folder, or into a folder of Git. A target goes up
// first and down then: after the name of another link ".." would lead to a place that nobody can see here.
func leadsOut(p, target string) bool {
	if strings.HasPrefix(target, "/") {
		return true
	}
	up, down := 0, false
	for name := range strings.SplitSeq(target, "/") {
		switch {
		case name == "" || name == ".":
		case name == ".." && down, isGit(name):
			return true
		case name == "..":
			up++
		default:
			down = true
		}
	}
	return up > strings.Count(p, "/")
}
