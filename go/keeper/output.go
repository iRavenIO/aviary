package keeper

import (
	"crypto/sha512"
	"encoding/hex"
	"hash"
	"io"
	"sync"

	"github.com/iRavenIO/aviary/go/run"
)

// output counts and hashes one stream of the program while it is copied.
type output struct {
	to    io.Writer
	live  io.Writer   // gets everything and never fails; nil: nobody
	lost  func(error) // told once when not all of it could be kept
	ended chan struct{}

	mu       sync.Mutex
	sum      hash.Hash
	n        int64
	complete bool
	kept     int64 // the first bytes, which are in the file
	short    bool  // not all of it was kept
}

func newOutput(to io.Writer, lost func(error)) *output {
	return &output{to: to, lost: lost, ended: make(chan struct{}), sum: sha512.New384()}
}

// copy takes everything from r, also when nothing more can be written to the other side: the program
// must not wait for a reader, and the numbers are over all bytes.
func (o *output) copy(r io.Reader) {
	defer close(o.ended)
	buf := make([]byte, 32<<10)
	for {
		n, err := r.Read(buf)
		o.mu.Lock()
		o.sum.Write(buf[:n])
		o.n += int64(n)
		o.complete = err == io.EOF
		o.mu.Unlock()
		if n > 0 && o.live != nil {
			_, _ = o.live.Write(buf[:n])
		}
		if n > 0 && o.to != nil {
			kept, werr := o.to.Write(buf[:n])
			o.mu.Lock()
			o.kept += int64(kept)
			o.short = werr != nil
			o.mu.Unlock()
			if werr != nil {
				o.to = nil
				o.lost(werr)
			}
		}
		if err != nil {
			return
		}
	}
}

// total gives the digest only when the program closed the stream.
func (o *output) total() run.StreamTotal {
	o.mu.Lock()
	defer o.mu.Unlock()
	t := run.StreamTotal{Bytes: o.n}
	if o.complete {
		t.Digest = "sha384:" + hex.EncodeToString(o.sum.Sum(nil))
	}
	return t
}

// cut gives the number of bytes that were kept, or nil when that is all.
func (o *output) cut() *int64 {
	o.mu.Lock()
	defer o.mu.Unlock()
	if !o.short {
		return nil
	}
	kept := o.kept
	return &kept
}

// capped writes the first left bytes, and gives errQuota for more.
type capped struct {
	w    io.Writer
	left int64
}

func (c *capped) Write(b []byte) (int, error) {
	fits := b[:min(int64(len(b)), c.left)]
	n, err := c.w.Write(fits)
	c.left -= int64(n)
	if err == nil && len(fits) < len(b) {
		err = errQuota
	}
	return n, err
}
