package runapi

import (
	"context"

	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// The rights by which the results of a run are removed.
const (
	rightCreator = "creator"
	rightDelete  = "deleterecords"
)

func whose(right string) string {
	if right == rightCreator {
		return "the one who created the run"
	}
	return "somebody with the right `" + rightDelete + "`"
}

// created: the access is of the one who created the run, by the name that the cluster wrote into both.
func (c *call) created(a cluster.Access) bool {
	return c.known.Creator != "" && c.known.Creator == a.By
}

func (c *call) removeResults() error {
	value, err := c.body()
	if err != nil {
		return err
	}
	if len(value.Members()) != 0 {
		return refuse(run.InvalidRequest, "The body is an empty object.", nil)
	}
	if !c.there {
		return record.ErrRunLives
	}
	if err := c.allowed(); err != nil {
		return err
	}
	right := rightDelete
	if c.created(c.access) {
		right = rightCreator
	}
	gone, files, err := c.Core.RemoveResults(context.WithoutCancel(c.r.Context()), c.run, right, c.access.Actor())
	if err != nil {
		return err
	}
	c.patience()
	return c.reply(struct {
		ID string `json:"id"`
		run.ResultsRemoved
		Files int64 `json:"files"`
	}{c.run, run.ResultsRemoved{RemovedAt: run.Time{Time: gone.At}, By: gone.Right}, files})
}
