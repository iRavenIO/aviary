package client

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/line"
)

// KeptFolder names a folder of this machine that a run has a live copy of (docs/adr/0026).
type KeptFolder struct {
	Dir string `json:"dir"`
	// State is the folder with what was there before the run changed it. Only Undo and the person take something from it.
	State string `json:"state"`
	// Exclude are names that stay on their side, beside the built-in ones.
	Exclude []string `json:"exclude,omitempty"`
}

// NewKeptFolder looks whether dir can have a live copy.
func NewKeptFolder(ctx context.Context, dir, state string, exclude []string) (*KeptFolder, error) {
	dir, err := filepath.Abs(dir)
	if err == nil {
		dir, err = filepath.EvalSymlinks(dir)
	}
	if err != nil {
		return nil, err
	}
	if state, err = filepath.Abs(state); err != nil {
		return nil, err
	}
	home, err := os.UserHomeDir()
	if err == nil {
		home, err = filepath.EvalSymlinks(home)
	}
	if err != nil {
		return nil, err
	}
	if rel, err := filepath.Rel(dir, home); err == nil && rel != ".." && !strings.HasPrefix(rel, "../") {
		return nil, fmt.Errorf("client: %s has your home folder in it: name the folder of one project", dir)
	}
	k := &KeptFolder{Dir: dir, State: state, Exclude: exclude}
	s := k.sync(nil)
	if err := s.Open(ctx); err != nil {
		return nil, err
	}
	return k, s.Close()
}

func (k *KeptFolder) sync(told func(live.Status)) *live.Sync {
	return &live.Sync{Dir: k.Dir, State: k.State, Exclude: k.Exclude, Told: told}
}

// Folder answers the channel files of a line.
type Folder struct {
	sync *live.Sync
	turn chan struct{}
}

// Open takes the folder until Close. told gets the status after each look.
func (k *KeptFolder) Open(ctx context.Context, told func(live.Status)) (*Folder, error) {
	f := &Folder{sync: k.sync(told), turn: make(chan struct{}, 1)}
	return f, f.sync.Open(ctx)
}

// Close gives the folder back. It waits for an answer that is going on, so end that one first.
func (f *Folder) Close() error {
	f.turn <- struct{}{}
	return f.sync.Close()
}

// Answer keeps the folder the same as the one of the run, until one phase of the run is over or the stream is.
func (f *Folder) Answer(ctx context.Context, r *line.Request) error { return f.Serve(ctx, asStream{r}) }

// Serve is Answer for any stream.
func (f *Folder) Serve(ctx context.Context, c io.ReadWriteCloser) error {
	select {
	case f.turn <- struct{}{}: // the one before sees the end of its stream too
		defer func() { <-f.turn }()
	case <-ctx.Done():
		return ctx.Err()
	}
	_, err := f.sync.Run(ctx, c)
	return err
}

// asStream lets the end of a live copy take the whole request back.
type asStream struct{ *line.Request }

func (s asStream) Close() error { s.Fail(); return nil }

// Undo gives the folder back what it had before the run changed it, and returns what stays since somebody changed it later.
func (k *KeptFolder) Undo(ctx context.Context) ([]string, error) {
	s := k.sync(nil)
	if err := s.Open(ctx); err != nil {
		if errors.Is(err, live.ErrBusy) {
			err = fmt.Errorf("%w: stop the line of the run first", err)
		}
		return nil, err
	}
	stays, err := s.Undo(ctx)
	return stays, errors.Join(err, s.Close())
}
