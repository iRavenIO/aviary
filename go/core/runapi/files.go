package runapi

import (
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"slices"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/run"
)

// The names of the files of the kind `result`, which the keeper sends. resultFile is JSON in the form of the contract;
// the others are the parts, named as there.
const (
	resultFile = "result.json"
	maxResult  = 2 << 20
)

var partNames = []run.PartName{run.PartPatch, run.PartChanges, run.PartOutputs}

var digestForm = regexp.MustCompile(`^[0-9a-f]{96}$`)

func (c *call) getBlob() error {
	digest := c.r.PathValue("rest")
	if !digestForm.MatchString(digest) {
		return refuse(run.InvalidRequest, "A digest has 96 digits.", map[string]any{"member": "sha384"})
	}
	if !c.there {
		return refuse(run.NotFound, "No record of this run names such bytes.", nil)
	}
	file, content, err := c.Core.OpenBlob(c.r.Context(), c.run, digest)
	return c.from(file, content, err, "application/octet-stream")
}

// from sends a file from the position that the client asked for.
func (c *call) from(file intake.File, content io.ReadCloser, err error, form string) error {
	if intake.IsCode(err, intake.CodeNotFound) {
		return refuse(run.NotFound, "The run has no such bytes.", nil)
	} else if err != nil {
		return err
	}
	defer func() { _ = content.Close() }()
	position, err := c.number("position", 0, 0, mostWhole)
	if err != nil {
		return err
	}
	if position > file.Size {
		return refuse(run.PositionOutOfRange, "The position is behind the end of the bytes.", map[string]any{"bytes": file.Size})
	}
	if _, err := io.CopyN(io.Discard, content, position); err != nil {
		return err
	}
	return c.download(content, file.Size-position, form)
}

// results are the files of the last result. Before there is any, that is the state of the run and no fault.
func (c *call) results() (map[string]intake.File, error) {
	none := refuse(run.WrongState, "The run has no result yet.", nil)
	if c.known.Expired {
		none = refuse(run.ContentExpired, "The result was kept for its time and is gone.", nil)
	}
	if gone := c.known.ResultsRemoved; gone != nil {
		none = refuse(run.ContentExpired, "The result was removed by "+whose(gone.Right)+".", map[string]any{"reason": "removed", "removed_at": run.Time{Time: gone.At}})
	}
	if !c.there {
		return nil, none
	}
	files, err := c.Core.List(c.r.Context(), c.run)
	if err != nil {
		return nil, err
	}
	out := map[string]intake.File{}
	var last intake.File
	for _, file := range files {
		if _, is := file.Checkpoint(); is {
			last = file
		} else if file.Kind == intake.FileResult {
			out[file.Name] = file
		}
	}
	// When the changes did not come at the end, those of the last checkpoint are what is left of them.
	if _, there := out[intake.ChangesName]; !there && last.Name != "" && c.known.Row.State != "" {
		out[intake.ChangesName] = last
		return out, nil
	}
	if _, there := out[resultFile]; !there {
		return nil, none
	}
	return out, nil
}

func (c *call) getResult() error {
	files, err := c.results()
	if err != nil {
		return err
	}
	at, checkpoint := files[intake.ChangesName].Checkpoint()
	out := run.Result{CollectedAt: run.Time{Time: at}}
	if _, there := files[resultFile]; there {
		_, content, err := c.Core.Open(c.r.Context(), c.run, intake.FileResult, resultFile)
		if err != nil {
			return err
		}
		text, err := io.ReadAll(io.LimitReader(content, maxResult))
		if err = errors.Join(err, content.Close()); err != nil {
			return err
		}
		if out, err = resultOf(text); err != nil {
			return err
		}
	}
	// The core says itself what it knows: which run, whether it is over, and which bytes it has.
	out.RunID, out.FromMachine, out.Complete = c.run, true, out.Complete && c.known.Row.State != ""
	said := out.Parts
	out.Parts = []run.ResultPart{}
	for _, name := range partNames {
		file, there := files[string(name)]
		if !there {
			continue
		}
		part := run.ResultPart{Part: name, Bytes: file.Size, Digest: "sha384:" + file.SHA384}
		if name == run.PartChanges && checkpoint {
			part.Checkpoint, out.Complete = &run.Time{Time: at}, false
		} else if i := slices.IndexFunc(said, func(p run.ResultPart) bool { return p.Part == name }); i >= 0 {
			part.Changed, part.Deleted = said[i].Changed, said[i].Deleted
		}
		out.Parts = append(out.Parts, part)
	}
	return c.reply(out)
}

// resultOf reads the result that a keeper wrote. It holds words of the program, so each member stays in its bounds.
func resultOf(text []byte) (out run.Result, err error) {
	if err := json.Unmarshal(text, &out); err != nil {
		return out, errors.New("runapi: the result of the run cannot be read")
	}
	if out.ExitStatus != nil && (*out.ExitStatus < 0 || *out.ExitStatus > 255) || out.RefusedToolCalls < 0 || out.CollectedAt.IsZero() {
		return out, errors.New("runapi: the result of the run is out of its bounds")
	}
	if utf8.RuneCountInString(out.LastMessage) > 262144 {
		out.LastMessage, out.LastMessageCut = string([]rune(out.LastMessage)[:262144]), true
	}
	if runes := []rune(out.ErrorOutput); len(runes) > 2048 {
		out.ErrorOutput = string(runes[len(runes)-2048:])
	}
	for i := range out.Parts {
		for _, n := range []**int64{&out.Parts[i].Changed, &out.Parts[i].Deleted} {
			if *n != nil && **n < 0 {
				*n = nil
			}
		}
	}
	return out, nil
}

func (c *call) getResultPart() error {
	name := c.r.PathValue("rest")
	if !slices.Contains(partNames, run.PartName(name)) {
		return refuse(run.NotFound, "A result has no such part.", nil)
	}
	files, err := c.results()
	if err != nil {
		return err
	}
	stored := name
	if file, there := files[name]; there {
		stored = file.Name
	}
	file, content, err := c.Core.Open(c.r.Context(), c.run, intake.FileResult, stored)
	form := "application/gzip"
	if name == string(run.PartPatch) {
		form = "application/octet-stream"
	}
	return c.from(file, content, err, form)
}
