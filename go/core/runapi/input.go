package runapi

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/run"
)

// partBytes is the most that one part of an upload has. A client sends as much at once.
const partBytes = 8 << 20

// inputFiles is the one input that comes to the core. Its name is the one of the upload too, under which the keeper fetches
// it. A prompt and an environment go on to the keeper, and the core never keeps them.
const inputFiles = string(run.InputFiles)

func isFiles(c *call) bool { return c.r.PathValue("rest") == inputFiles }

func (c *call) getInput() error {
	if !isFiles(c) {
		return c.live()
	}
	want, err := c.declared(c.r.Context())
	if err != nil {
		return err
	}
	received, err := c.Core.Uploaded(c.r.Context(), c.run, want)
	if err != nil {
		return err
	}
	return c.inputIs(want, received)
}

func (c *call) putInput() error {
	if !isFiles(c) {
		return c.live()
	}
	if err := c.query([]string{"position"}); err != nil {
		return err
	}
	at, err := c.number("position", 0, 0, mostWhole)
	if err != nil {
		return err
	}
	want, err := c.declared(c.r.Context())
	if err != nil {
		return err
	}
	leave, err := c.enter(c.run, c.access.By)
	if err != nil {
		return err
	}
	defer leave()
	want.By = c.access.Actor()
	received, err := c.Core.Upload(c.r.Context(), c.run, want, at, &slowBody{call: c, most: partBytes}, func() error {
		// The part may have taken a minute.
		if err := c.allowed(); err != nil {
			return err
		}
		_, err := c.declared(c.r.Context())
		return err
	})
	var known *run.Error
	switch {
	case errors.As(err, &known):
		return known
	case errors.Is(err, core.ErrClosed):
		return refuse(run.Unavailable, "The core is ending. Send the input again.", nil)
	case errors.Is(err, core.ErrPosition):
		return refuse(run.WrongPosition, "The part does not begin where the last one ended.", map[string]any{"received_bytes": received})
	case errors.Is(err, core.ErrDigest):
		return refuse(run.DigestMismatch, "The bytes do not have the declared digest. The input begins again.", nil)
	case errors.Is(err, core.ErrTooLong):
		return refuse(run.TooLarge, "The input is larger than the run declares. It begins again.", map[string]any{"limit_bytes": want.Size})
	case errors.Is(err, core.ErrNoRoom):
		return refuse(run.TooLarge, "The run has no room for the input.", nil)
	case intake.IsCode(err, intake.CodeCut):
		return refuse(run.LogUnavailable, "The core has no room now.", nil)
	case intake.IsCode(err, intake.CodeRefused):
		return refuse(run.WrongState, "The place does not let this run begin.", nil)
	case err != nil:
		return err
	}
	c.patience()
	return c.inputIs(want, received)
}

func (c *call) inputIs(want intake.File, received int64) error {
	state := "partial"
	switch received {
	case 0:
		state = "missing"
	case want.Size:
		state = "complete"
	}
	return c.reply(run.InputStatus{Input: run.InputFiles, State: state, ReceivedBytes: received, Bytes: want.Size})
}

// declared is the upload that the request of the run names, as the operator tells it, while the run waits for it.
func (c *call) declared(ctx context.Context) (intake.File, error) {
	// The run may have begun since the call came. Records alone do not say so: a keeper writes some while it prepares.
	if _, err := c.state(ctx); err != nil {
		return intake.File{}, err
	}
	listing, err := c.Directory.Runs(ctx)
	if err != nil {
		return intake.File{}, refuse(run.Unavailable, "Nobody can tell now what the run waits for.", nil)
	}
	one, there := listing.Runs[c.run]
	var says struct{ State run.State }
	_ = json.Unmarshal(one.Shown, &says) // without a state it waits for nothing
	switch {
	case !there || c.access.Ended || c.known.Row.State != "" || c.known.Row.Started || says.State != run.Preparing && says.State != run.Waiting:
		return intake.File{}, refuse(run.WrongState, "The run does not wait for an input.", map[string]any{"state": says.State})
	case one.Upload == nil:
		return intake.File{}, refuse(run.NotFound, "The run declares no such input.", nil)
	}
	return intake.File{Kind: intake.FileUpload, Name: inputFiles, Size: one.Upload.Bytes, SHA384: one.Upload.SHA384}, nil
}

// slowBody is the body of a request that may take its time, but not stand still. With most, it has no more bytes than that.
type slowBody struct {
	call *call
	most int64
	read int64
}

func (b *slowBody) Read(into []byte) (int, error) {
	control := http.NewResponseController(b.call.w)
	_ = control.SetReadDeadline(time.Now().Add(or(b.call.Slow, slow)))
	n, err := b.call.r.Body.Read(into)
	if err == io.EOF {
		// Not before: the server itself reads what is left of a body, and would wait for ever.
		_ = control.SetReadDeadline(time.Time{})
	}
	if b.read += int64(n); b.most > 0 && b.read > b.most {
		return 0, refuse(run.TooLarge, "The part is too large.", map[string]any{"limit_bytes": b.most})
	}
	return n, err
}

func (b *slowBody) Close() error { return b.call.r.Body.Close() }
