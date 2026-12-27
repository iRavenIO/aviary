package run

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
)

// EndReport is what a keeper leaves for the operator when it ends. The keeper has no right at the API server, so this
// message of its container is its one way to say how the run ended. The kubelet cuts it at 4 KiB, so it holds the end
// alone. Fault stands alone: the keeper could not begin.
type EndReport struct {
	State   State  `json:"state,omitempty"`
	End     *End   `json:"end,omitempty"`
	Failure Code   `json:"failure,omitempty"`
	Cause   string `json:"cause,omitempty"`   // beside start_failed: one of the words below, or nothing
	Visit   *Visit `json:"visit,omitempty"`   // beside CauseVisitor: who came, and where
	Log     string `json:"log,omitempty"`     // LogWhole or LogBroken
	Refusal string `json:"refusal,omitempty"` // the last word of the core, when it refused the keeper
	Fault   string `json:"fault,omitempty"`
}

// Visit is the connection that a listener of the keeper took and that was not the keeper's own.
type Visit struct {
	From    string `json:"from"`     // the IP address it came from
	Port    int    `json:"port"`     // of the listener
	AfterMS int64  `json:"after_ms"` // since the listeners were opened
	Reports int    `json:"reports"`  // of the probe that had counted by then
}

// What an EndReport says of the log.
const (
	LogWhole  = "whole"
	LogBroken = "broken"
)

// What kept a run from its start, as far as the keeper knows. The operator has a sentence for each and takes no other word.
const (
	CauseRuleLate = "rule-late" // the probe came through the rule of the network
	CauseVisitor  = "visitor"   // somebody reached a listener of the keeper that the rule closes
	CauseWall     = "wall"      // nobody can say that the rule holds
	CauseMachine  = "machine"   // the machine was lost, or did not get ready
	CauseGateway  = "gateway"   // a part of the keeper was lost
)

// The statuses with which a keeper ends that leaves an EndReport. With any other the keeper died, or it was called
// with bad arguments (2).
const (
	KeeperDone        = 0 // the program ended by itself, with any status
	KeeperFault       = 1 // the keeper could not begin
	KeeperFailed      = 3 // the run failed
	KeeperInterrupted = 4
	KeeperLogBroken   = 5 // the run is over, however it ended, and its log is not whole
)

// ReportOf is the report of a run that is over.
func ReportOf(r Run, logWhole bool, refusal string) EndReport {
	e := EndReport{State: r.State, End: r.End, Log: LogWhole, Refusal: refusal}
	if !logWhole {
		e.Log = LogBroken
	}
	if r.Failure != nil {
		e.Failure = r.Failure.Code
	}
	return e
}

// ParseEndReport reads the form of an EndReport, whole or not at all. What it says is for the reader to check: the
// keeper reads bytes from the program.
func ParseEndReport(text string) (EndReport, error) {
	d := json.NewDecoder(bytes.NewReader([]byte(text)))
	d.DisallowUnknownFields()
	var e EndReport
	if err := d.Decode(&e); err != nil {
		return EndReport{}, err
	}
	if _, err := d.Token(); !errors.Is(err, io.EOF) {
		return EndReport{}, errors.New("run: more than one value")
	}
	return e, nil
}
