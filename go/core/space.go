package core

import (
	"errors"
	"fmt"
	"io"
	"os"
	"sync"

	"github.com/iRavenIO/aviary/go/core/intake"
)

// overQuota is how far the records of a run may go above its quota. Its keeper sends what its spool still holds
// after the run was cut off; a keeper that does not stop is stopped here.
const overQuota = 64 << 20

// room is the space of one run, with what is being written now.
type room struct {
	used, quota int64
	// coming is what is on its way and not kept yet.
	coming int64
	cut    bool
}

// space watches over the disk: the quota of each run, and the reserve for all.
type space struct {
	mu   sync.Mutex
	runs map[string]*room
	full bool
}

func (c *Core) room(run string) (*room, error) {
	if known := c.space.runs[run]; known != nil {
		return known, nil
	}
	row, there, err := c.state.run(run)
	if err != nil {
		return nil, err
	}
	if !there {
		return nil, errGone
	}
	made := &room{used: row.used, quota: row.quota, cut: row.cut}
	c.space.runs[run] = made
	return made, nil
}

// take asks for room for a part of a body or a file. came ends the asking. charge is for what is in the log.
func (c *Core) take(run string, n int64) error {
	if c.isFull() {
		return errFull
	}
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	r, err := c.room(run)
	if err != nil {
		return err
	}
	if r.cut || r.used+r.coming+n > r.quota {
		return errQuota
	}
	r.coming += n
	return nil
}

// came says what became of n bytes on their way: they are kept, or they are gone. replaced is what went with them.
func (c *Core) came(run string, n int64, kept bool, replaced int64) {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	r := c.space.runs[run]
	if r == nil {
		return
	}
	r.coming -= n
	if kept {
		r.used += n - replaced
	}
}

func (c *Core) charge(run string, n int64) error {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	r, err := c.room(run)
	if err != nil {
		return err
	}
	r.used += n
	return nil
}

func (c *Core) forgetRoom(run string) {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	delete(c.space.runs, run)
	c.beats.forget(run)
}

// cutOf says whether the run has to be cut off now, and why.
func (c *Core) cutOf(run string) (string, error) {
	c.space.mu.Lock()
	r, err := c.room(run)
	cut := err == nil && r.cut
	c.space.mu.Unlock()
	switch {
	case err != nil:
		return "", err
	case cut:
		return intake.CutQuota, nil
	case c.isFull():
		return intake.CutFull, nil
	}
	return "", nil
}

// isFull looks at the disk. It is full when less than the reserve is free, or when a write said so. It has room
// again when there is place for the reserve twice; then the reserve is made again.
func (c *Core) isFull() bool {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	free, err := c.free()
	switch {
	case err != nil:
		c.trouble("the free space of the disk is not known", err)
		c.space.full = true
	case !c.space.full && free < c.Reserve:
		c.space.full = true
		c.trouble("the disk is full, and every run is cut off", nil)
	case c.space.full && free >= 2*c.Reserve:
		if err := c.makeReserve(); err != nil {
			c.trouble("the reserve was not made", err)
			break
		}
		c.space.full = false
		c.Log.Info("the disk has room again")
	}
	return c.space.full
}

// failed looks at an error of a write. When the disk has no room it gives the reserve free, so that the keeper's
// next try finds some.
func (c *Core) failed(err error) {
	if !isFull(err) {
		return
	}
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	c.space.full = true
	c.trouble("the disk is full, and the reserve is used now", err)
	if err := os.Remove(c.path(fileReserve)); err != nil && !errors.Is(err, os.ErrNotExist) {
		c.trouble("the reserve was not given free", err)
	}
}

// makeReserve holds space with a file of real blocks.
func (c *Core) makeReserve() (err error) {
	path := c.path(fileReserve)
	have, err := os.Lstat(path)
	if err == nil && have.Mode().IsRegular() && have.Size() == c.Reserve {
		return nil
	}
	if err == nil || !errors.Is(err, os.ErrNotExist) {
		if err := os.Remove(path); err != nil {
			return err
		}
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = io.CopyN(file, zeros{}, c.Reserve)
	if err = errors.Join(err, file.Sync(), file.Close()); err != nil {
		return errors.Join(fmt.Errorf("core: the reserve: %w", err), os.Remove(path))
	}
	return nil
}

type zeros struct{}

func (zeros) Read(into []byte) (int, error) {
	clear(into)
	return len(into), nil
}

// What an object takes on the disk beside its own bytes: the rest of its last block, and its row.
const (
	block    = 4096
	rowBytes = 1024
)

// costs gives what the quota counts for an object of this encrypted size. With its bytes alone, a run could fill the
// disk with files of one byte.
func costs(encrypted int64) int64 { return (encrypted+block-1)/block*block + rowBytes }
