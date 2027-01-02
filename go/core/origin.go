package core

import (
	"context"
	"errors"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// Origin is who created a run, and when, as the place says it. The creator may read the run also after the place
// has forgotten it.
type Origin struct {
	// Creator is the stamped name. Empty: nobody knows it.
	Creator string
	Created time.Time
	// Request is the digest of the request that created the run, for the statement about its keys. Empty: none did.
	Request string
	// StartBefore and StartOnce are the two words of the request about its start: see [Core.Hello]. Empty: it has none.
	StartBefore time.Time
	StartOnce   string
	// Resumes is the run whose saved state this one goes on from. Empty: none.
	Resumes string
}

func (o Origin) bytes() ([]byte, error) {
	fields := []record.Member{record.Field("creator", record.TextValue(o.Creator)),
		record.Field("created", record.WholeValue(o.Created.UnixMicro())), record.Field("request", record.TextValue(o.Request))}
	if !o.StartBefore.IsZero() {
		fields = append(fields, record.Field("start_before", record.WholeValue(o.StartBefore.UnixMicro())))
	}
	if o.StartOnce != "" {
		fields = append(fields, record.Field("start_once", record.TextValue(o.StartOnce)))
	}
	if o.Resumes != "" {
		fields = append(fields, record.Field("resumes", record.TextValue(o.Resumes)))
	}
	return record.ObjectValue(fields...).Canonical()
}

func originOf(text []byte) (Origin, error) {
	value, err := record.Parse(text, record.MaxLine)
	if err != nil {
		return Origin{}, errDamaged
	}
	creator, hasCreator := value.Get("creator").Text()
	created, hasCreated := value.Get("created").Whole()
	request, hasRequest := value.Get("request").Text()
	if !hasCreator || !hasCreated || !hasRequest {
		return Origin{}, errDamaged
	}
	out := Origin{Creator: creator, Created: time.UnixMicro(created).UTC(), Request: request}
	if before, there := value.Get("start_before").Whole(); there {
		out.StartBefore = time.UnixMicro(before).UTC()
	}
	out.StartOnce, _ = value.Get("start_once").Text()
	out.Resumes, _ = value.Get("resumes").Text()
	return out, nil
}

// origin asks the place about a run that is new here. It can take a while, so nobody holds c.mu for it.
func (c *Core) origin(ctx context.Context, run string) (Origin, error) {
	_, there, err := c.state.run(run)
	if err != nil || there || c.Origin == nil {
		return Origin{Created: time.UnixMicro(0)}, err
	}
	return c.Origin(ctx, run)
}

// opened gives what stands wrapped in a column of a run.
func (c *Core) opened(run, column string, text func(string) string) ([]byte, error) {
	// Also of a run that is being removed.
	row, there, err := c.state.run(run)
	if err != nil {
		return nil, err
	}
	if !there {
		return nil, errGone
	}
	key, err := c.keyOf(row)
	if err != nil {
		return nil, err
	}
	var wrapped []byte
	if _, err := c.state.one("SELECT "+column+" FROM runs WHERE id = ?", []any{run}, &wrapped); err != nil || len(wrapped) == 0 {
		return nil, err
	}
	raw, err := key.Unwrap(wrapped, text(run))
	if err != nil {
		return nil, errors.Join(errDamaged, err)
	}
	return raw, nil
}
