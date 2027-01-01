package core

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// ResultsRemoval is who had the results of a run removed, by which right, and when.
type ResultsRemoval struct {
	At    time.Time
	Right string
	By    record.Actor
}

func resultsText(run string) string { return "aviary-store/v1 results " + run }

// RemoveResults takes the results and the saved states of an ended run away before their time, and leaves its records and its
// bodies. The log gets an entry with the right, and a digest of who it was. The caller has checked the right.
//
// files is how many went. A second call gives the first removal and takes no more than a file that came late.
func (c *Core) RemoveResults(ctx context.Context, run, right string, by record.Actor) (gone ResultsRemoval, files int64, err error) {
	if right == "" {
		return gone, 0, errors.New("core: a removal has its right")
	}
	if err := by.Check(); err != nil {
		return gone, 0, err
	}
	leave, err := c.enter()
	if err != nil {
		return gone, 0, err
	}
	defer leave()
	ctx = context.WithoutCancel(ctx)
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.own(ctx, run); err != nil {
		return gone, 0, err
	}
	if known, _, err := c.inLog(ctx, run); err != nil {
		return gone, 0, err
	} else if known.State == "" {
		return gone, 0, record.ErrRunLives
	}
	first, err := c.resultsRemoved(run)
	if err != nil {
		return gone, 0, err
	}
	counted, bytes, err := c.count(run, intake.FileResult, intake.FileState)
	if err != nil || first != nil && len(counted) == 0 {
		if first != nil {
			gone = *first
		}
		return gone, 0, err
	}
	files = int64(len(counted))
	is := func(o object) bool { return counted[o.id] }
	if first != nil {
		if err := c.signed(func(w *record.Writer) error { return w.NoteExpired(ctx, run, "results", files, bytes) }); err != nil {
			c.failed(err)
			return gone, 0, err
		}
		_, _, err := c.takeAway(run, is, "")
		return *first, files, err
	}
	gone = ResultsRemoval{At: c.Now().UTC().Truncate(time.Millisecond), Right: right, By: by}
	if files == 0 {
		return gone, 0, nil
	}
	salt := make([]byte, 32)
	_, _ = rand.Read(salt) // it never fails
	said, err := json.Marshal(saidOfResults{At: gone.At, Right: right, Kind: by.Kind, ID: by.ID, VouchedBy: by.VouchedBy, VoucherID: by.VoucherID,
		Salt: base64.StdEncoding.EncodeToString(salt)})
	if err != nil {
		return gone, 0, err
	}
	// Until the files are gone it counts for nothing: expired is not set.
	if err := c.state.exec("UPDATE runs SET said = ?, expired = 0 WHERE id = ?", c.wrap.Wrap(said, resultsText(run)), run); err != nil {
		return gone, 0, err
	}
	if err := c.signed(func(w *record.Writer) error {
		return w.NoteRemoved(ctx, run, right, digestOfSaid(said), files, bytes)
	}); err != nil {
		c.failed(err)
		return gone, 0, err
	}
	_, _, err = c.takeAway(run, is, "left = 0, expired = 1")
	return gone, files, err
}

type saidOfResults struct {
	At        time.Time `json:"at"`
	Right     string    `json:"right"`
	Kind      string    `json:"kind"`
	ID        string    `json:"id"`
	VouchedBy string    `json:"vouched_by"`
	VoucherID string    `json:"voucher_id"`
	Salt      string    `json:"salt"`
}

// resultsRemoved gives the removal that took the results away, and nil when nobody did.
func (c *Core) resultsRemoved(run string) (*ResultsRemoval, error) {
	var wrapped []byte
	if there, err := c.state.one("SELECT said FROM runs WHERE id = ? AND expired = 1 AND going = 0 AND said != x''", []any{run}, &wrapped); err != nil || !there {
		return nil, err
	}
	raw, err := c.wrap.Unwrap(wrapped, resultsText(run))
	if err != nil {
		return nil, err
	}
	var said saidOfResults
	if err := json.Unmarshal(raw, &said); err != nil {
		return nil, err
	}
	return &ResultsRemoval{At: said.At, Right: said.Right,
		By: record.Actor{Kind: said.Kind, ID: said.ID, VouchedBy: said.VouchedBy, VoucherID: said.VoucherID}}, nil
}
