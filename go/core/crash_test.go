package core

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

const childVariable = "AVIARY_CORE_CHILD"

func TestMain(m *testing.M) {
	if order := os.Getenv(childVariable); order != "" {
		child(order)
		return
	}
	os.Exit(m.Run())
}

// child is another process with a core on the volume. The order is what it does, the volume, and the folder with
// the keys and the mark.
func child(order string) {
	parts := strings.Split(order, "|")
	keys := FileKeys(parts[2])
	options := Options{Dir: parts[1], Keys: keys, StoreKey: keys, Marks: FileMarks(filepath.Join(parts[2], "mark")), Reserve: 1 << 20}
	if parts[0] == "die" {
		// The step is in the log, and nobody has heard of it.
		options.after = func() { os.Exit(7) }
	}
	ctx := context.Background()
	c, err := Open(ctx, options)
	if err != nil {
		fmt.Println("error", err)
		os.Exit(1)
	}
	who := intake.Keeper{Run: runA, Number: 1}
	w, err := c.Hello(ctx, who, intake.Hello{Spool: spool1})
	if err != nil {
		fmt.Println("error", err)
		os.Exit(1)
	}
	for at, round := w.Position, 0; ; round++ {
		items := []intake.Item{numbered(at + 1), numbered(at + 2), numbered(at + 3), numbered(at + 4)}
		if round < 3 {
			items[2] = beat()
		}
		taken, err := c.Take(ctx, who, intake.Batch{Spool: spool1, First: at + 1, Items: items})
		if err != nil {
			fmt.Println("error", err)
			os.Exit(1)
		}
		at = taken.Position
		fmt.Println(at)
	}
}

func numbered(at int64) intake.Item { return event("item " + strconv.FormatInt(at, 10)) }

func (p *place) child(t *testing.T, order string) *exec.Cmd {
	t.Helper()
	cmd := exec.Command(must(os.Executable()))
	cmd.Env = append(os.Environ(), childVariable+"="+order+"|"+p.options.Dir+"|"+string(p.options.Keys.(FileKeys)))
	cmd.Stderr = os.Stderr
	return cmd
}

func TestAStopBetweenTheLogAndTheAnswer(t *testing.T) {
	p := newPlace(t)
	p.now.Store(time.Now().UnixMicro()) // the other process has the clock of the machine
	c := p.open()
	p.keeper(c, runA, 1, spool1).send(start())
	_ = c.Close()
	var ended *exec.ExitError
	if err := p.child(t, "die").Run(); !errors.As(err, &ended) || ended.ExitCode() != 7 {
		t.Fatal(err)
	}
	// The keeper has no answer, so it sends the same again. Two events and a heartbeat were one step.
	c = p.open()
	k := &keeper{t: t, core: c, who: intake.Keeper{Run: runA, Number: 1}, spool: spool1, at: 1}
	if w := k.hello(); w.Position != 4 {
		t.Errorf("the core says that it has %d items", w.Position)
	}
	if taken, err := k.batch(2, numbered(2), numbered(3), beat()); err != nil || taken.Position != 4 {
		t.Error(taken, err)
	}
	if got := summaries(t, c, runA); got != "Run started|item 2|item 3|Run heartbeat" {
		t.Error(got)
	}
	k.at = 4
	k.send(end("completed"))
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
}

func TestAStopBeforeTheLogHasIt(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	// The step is announced, and the program ends before the transaction of the log.
	must(0, c.settle(t.Context(), runA))
	must(0, c.state.exec("INSERT INTO steps (run, keeper, first, count, before, closes, done) VALUES (?, 1, 2, 2, 1, 0, 0)", runA))
	_ = c.Close()
	c = p.open()
	k.core = c
	if w := k.hello(); w.Position != 1 {
		t.Errorf("the core confirms %d items, and the log has one", w.Position)
	}
	k.send(event("one"), event("two"))
	if got := summaries(t, c, runA); got != "Run started|one|two" {
		t.Error(got)
	}
}

func TestAWriteThatFailedIsNoSuccessAfterANote(t *testing.T) {
	// A step fails, then the core writes something of its own into the run. That must not make the step look kept.
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	if _, err := k.batch(2, start()); !intake.IsCode(err, intake.CodeRefused) {
		t.Fatal(err)
	}
	if err := c.RaiseQuota(t.Context(), runA, 1<<40, person); err != nil {
		t.Fatal(err)
	}
	if w := k.hello(); w.Position != 1 || w.Quota != 1<<40 {
		t.Errorf("%+v", w)
	}
}

func TestAProgramThatIsKilledLosesNothingItConfirmed(t *testing.T) {
	p := newPlace(t)
	p.now.Store(time.Now().UnixMicro()) // the other process has the clock of the machine
	c := p.open()
	p.keeper(c, runA, 1, spool1).send(start())
	sender := c.sender
	_ = c.Close()
	confirmed := int64(1)
	for round := range 6 {
		cmd := p.child(t, "go")
		out := must(cmd.StdoutPipe())
		must(0, cmd.Start())
		t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
		lines := bufio.NewScanner(out)
		for i := 0; i < 2+3*round && lines.Scan(); i++ {
			at, err := strconv.ParseInt(lines.Text(), 10, 64)
			if err != nil {
				t.Fatal(lines.Text())
			}
			confirmed = at
		}
		time.Sleep(time.Duration(round) * 7 * time.Millisecond)
		must(0, cmd.Process.Kill())
		for lines.Scan() {
			if at, err := strconv.ParseInt(lines.Text(), 10, 64); err == nil {
				confirmed = at
			}
		}
		_ = cmd.Wait()
	}
	c = p.open()
	if c.sender != sender {
		t.Error("a kill made a new sender")
	}
	k := &keeper{t: t, core: c, who: intake.Keeper{Run: runA, Number: 1}, spool: spool1, at: confirmed}
	last := k.hello().Position
	k.send(end("completed"))
	// Every item is there once, in its place.
	all := records(t, c, runA)
	at := int64(0)
	for _, r := range all {
		text, _ := r.Get("summary").Text()
		at++
		if strings.HasPrefix(text, "item ") && text != "item "+strconv.FormatInt(at, 10) {
			t.Fatalf("the item %d is %q", at, text)
		}
	}
	if last < confirmed || at != last+1 || confirmed < 20 {
		t.Errorf("%d records, %d items, %d confirmed", at, last, confirmed)
	}
	if verdict := good(t, c, runA); !verdict.Passed() {
		t.Error(verdict.Faults)
	}
}

// failingLog fails in the way that a test says.
type failingLog struct {
	record.Store
	// early fails before the transaction, late after its end.
	early, late error
}

func (f *failingLog) Update(ctx context.Context, g func(record.Tx) error) error {
	if f.early != nil {
		return f.early
	}
	return errors.Join(f.Store.Update(ctx, g), f.late)
}

func (p *place) failing(c *Core) *failingLog {
	p.t.Helper()
	broken := &failingLog{Store: c.log}
	if err := c.openWriters(context.Background(), broken); err != nil {
		p.t.Fatal(err)
	}
	return broken
}

func TestAnErrorAtTheEndOfATransactionIsAskedOfTheLog(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	broken := p.failing(c)
	var fault *intake.Fault
	for name, set := range map[string]func(error){
		"not kept": func(err error) { broken.early = err }, "kept": func(err error) { broken.late = err }} {
		before := k.hello().Position
		set(errors.New("the disk went away"))
		_, err := k.batch(before+1, event(name))
		if !errors.As(err, &fault) || fault.Code != intake.CodeUnavailable || strings.Contains(fault.Message, "disk") {
			t.Errorf("%s: %v", name, err)
		}
		set(nil)
		if taken, err := k.batch(before+1, event(name)); err != nil || taken.Position != before+1 {
			t.Errorf("%s: %+v %v", name, taken, err)
		}
	}
	got := summaries(t, c, runA)
	if strings.Count(got, "not kept") != 1 || strings.Count(got, "kept") != 2 {
		t.Error(got)
	}
}
