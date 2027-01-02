package core

import (
	"bytes"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

func TestACheckpointHasOnePlaceAndNeverCutsARunOff(t *testing.T) {
	p := newPlace(t)
	p.options.Quota = 400_000
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	began := time.Date(2027, 1, 2, 3, 4, 5, 678_000_000, time.UTC)
	put := func(name string, size int) error {
		_, err := c.PutFile(t.Context(), k.who, intake.FileResult, name, bytes.NewReader(random(size)))
		return err
	}
	names := func() string {
		var all []string
		for _, f := range must(c.List(t.Context(), runA)) {
			all = append(all, f.Name)
		}
		return strings.Join(all, " ")
	}
	for i := range 4 {
		if err := put(intake.CheckpointName(began.Add(time.Duration(i)*time.Minute)), 50_000); err != nil {
			t.Fatal(i, err)
		}
	}
	if got := names(); got != "checkpoint/2027-01-02T03:07:05.678Z" {
		t.Errorf("the files: %s", got)
	}
	// Half of the quota stays for the records and the result, and the one from before stays too.
	if err := put(intake.CheckpointName(began.Add(time.Hour)), 180_000); !intake.IsCode(err, intake.CodeRefused) {
		t.Error(err)
	}
	if taken := k.send(event("after it")); taken.Cut != "" || names() != "checkpoint/2027-01-02T03:07:05.678Z" {
		t.Errorf("%+v, %s", taken, names())
	}
	if err := put("patch", 1000); err != nil || !strings.Contains(names(), "checkpoint/") {
		t.Errorf("%v, %s", err, names())
	}
	if err := put("changes", 1000); err != nil || names() != "patch changes" {
		t.Errorf("the changes of the end take the place of the checkpoint: %v, %s", err, names())
	}
	for _, name := range []string{"checkpoint/", "checkpoint/now", "checkpoint/2027-01-02T03:04:05Z", "checkpoint/2027-01-02T04:04:05.678+01:00"} {
		if _, is := (intake.File{Kind: intake.FileResult, Name: name}).Checkpoint(); is {
			t.Errorf("%q is a checkpoint", name)
		}
	}
}
