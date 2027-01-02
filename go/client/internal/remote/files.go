package remote

import (
	"context"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json/jsontext"
	"errors"
	"io"
	"os"

	"github.com/iRavenIO/aviary/go/files/archive"
)

type (
	// pack makes the archive File out of the folder Dir, a copy of a project that the daemon made.
	pack struct {
		Dir  string `json:"dir"`
		File string `json:"file"`
	}
	packed struct {
		stored
		// Left names what is not in the archive, and why. At most mostNamed are named.
		Left map[string]string `json:"left,omitempty"`
	}
)

func (s *Server) pack(body jsontext.Value) (work, bool, error) {
	var b pack
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	to, err := s.at(b.File)
	return func(ctx context.Context, _ *call) (any, error) {
		from, err := os.OpenRoot(b.Dir)
		if err != nil {
			return nil, err
		}
		defer func() { _ = from.Close() }()
		f, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return nil, err
		}
		sum := sha512.New384()
		left, err := archive.PackFolder(ctx, from, io.MultiWriter(f, sum), archive.DefaultMost())
		size, gone := f.Seek(0, io.SeekCurrent)
		if err = errors.Join(err, gone, f.Close()); err != nil {
			_ = os.Remove(to)
			return nil, err
		}
		for name := range left {
			if len(left) <= mostNamed {
				break
			}
			delete(left, name)
		}
		return packed{stored{size, "sha384:" + hex.EncodeToString(sum.Sum(nil))}, left}, nil
	}, false, err
}

// takeChanges brings the changed files of a run into the copy that pack was given.
func (s *Server) takeChanges(body jsontext.Value) (work, bool, error) {
	var b pack
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	f, err := s.file(b.File)
	return func(ctx context.Context, _ *call) (any, error) {
		defer func() { _ = f.Close() }()
		to, err := os.OpenRoot(b.Dir)
		if err != nil {
			return nil, err
		}
		defer func() { _ = to.Close() }()
		return none{}, archive.TakeChanges(ctx, f, s.path, to, archive.DefaultMost())
	}, false, err
}
