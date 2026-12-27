package main

import (
	"io/fs"

	"github.com/iRavenIO/aviary/helpers/av-diff/internal/ignore"
	"github.com/iRavenIO/aviary/helpers/av-diff/internal/tree"
)

// loadIgnore reads the base tree's `.gitignore` files and `.git/info/exclude`. fsys holds only those files, already read by the tree walk without following links.
func loadIgnore(fsys fs.FS) (tree.Ignorer, error) {
	m, err := ignore.Load(fsys)
	if err != nil || m == nil {
		return nil, err // a nil *Matcher must not become a non-nil interface
	}
	return m, nil
}
