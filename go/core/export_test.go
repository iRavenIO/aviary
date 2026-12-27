package core

import (
	"bytes"
	"io"
	"path/filepath"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// Whoever takes an export and does not read it holds a file, and no run waits for him.
func TestSlowReadersOfExportsHoldNobody(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	other := p.keeper(c, runB, 1, spool2)
	k.send(start(), event("a secret host"), end("completed"))
	other.send(start(), end("completed"))
	var slow []*Exported
	for _, run := range []string{runA, runA, runB, runB} {
		out, err := c.Export(t.Context(), run, false)
		if err != nil {
			t.Fatal(err)
		}
		slow = append(slow, out)
	}
	if _, err := c.Export(t.Context(), runA, false); !intake.IsCode(err, intake.CodeBusy) {
		t.Error("a run has more exports than its part", err)
	}
	done := make(chan error, 1)
	go func() {
		third := p.keeper(c, "run_01HZ0000000000000000000009", 1, spool1)
		_, err := third.batch(1, start(), event("goes on"))
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Error(err)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("slow readers hold all the runs")
	}
	// On the disk the file has no name, and is encrypted.
	if left := must(filepath.Glob(filepath.Join(p.options.Dir, prefixCopy+"*"))); len(left) != 0 {
		t.Error(left)
	}
	raw := make([]byte, slow[0].Size)
	if n, _ := slow[0].file.ReadAt(raw, 0); n == 0 || bytes.Contains(raw, []byte("secret host")) {
		t.Errorf("the export lies on the disk in clear (%d bytes)", n)
	}
	// It ends by itself when nobody reads.
	slow[0].silence = 10 * time.Millisecond
	must(slow[0].Read(make([]byte, 1)))
	for deadline := time.Now().Add(20 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		out, err := c.Export(t.Context(), runA, false)
		if err == nil {
			must(0, out.Close())
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("an export that nobody reads holds its place for ever")
		}
	}
	if _, err := slow[0].Read(make([]byte, 1)); err == nil {
		t.Error("a closed export can be read")
	}
	if text, err := io.ReadAll(slow[1]); err != nil || len(must(record.ReadExport(text)).Verify(record.PolicyHybrid).Faults) != 0 {
		t.Error("the neighbour was closed too", err)
	}
	// The end of the core does not wait for them.
	must(0, c.Close())
	if _, err := io.ReadAll(slow[2]); err == nil {
		t.Error("an export lives longer than its core")
	}
}
