//go:build unix

package recordsqlite

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// The test program starts itself again as another process, which writes a log and is killed.
const (
	childRole = "RECORDSQLITE_CHILD"
	childPath = "RECORDSQLITE_PATH"
	childStep = "RECORDSQLITE_STEP"
	// killSeconds is how long TestAProgramThatIsKilled goes on. Without it that is three seconds.
	killSeconds = "AVIARY_KILL_SECONDS"
)

func TestMain(m *testing.M) {
	roles := map[string]func(*Store) error{"steps": steps, "append": appendMany, "forever": forever, "limited": limited}
	role, isChild := roles[os.Getenv(childRole)]
	if !isChild {
		os.Exit(m.Run())
	}
	store, err := Open(os.Getenv(childPath))
	if err == nil {
		err = role(store)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(0) // with no Close, as a program that ends in a hurry
}

func child(role, path string, step int) *exec.Cmd {
	c := exec.Command(os.Args[0])
	c.Env = append(os.Environ(), childRole+"="+role, childPath+"="+path, childStep+"="+strconv.Itoa(step))
	return c
}

func killed(err error) bool {
	failed, ok := err.(*exec.ExitError)
	return ok && failed.Sys().(syscall.WaitStatus).Signal() == syscall.SIGKILL
}

// deadly kills the process at one of its steps: before each change, after the last one of a transaction,
// and after the commit.
type deadly struct {
	*Store
	left int
}

func (d *deadly) step() {
	if d.left--; d.left == 0 {
		_ = syscall.Kill(os.Getpid(), syscall.SIGKILL)
		select {}
	}
}

func (d *deadly) Update(ctx context.Context, f func(record.Tx) error) error {
	err := d.Store.Update(ctx, func(tx record.Tx) error {
		err := f(deadlyTx{tx, d})
		d.step()
		return err
	})
	d.step()
	return err
}

type deadlyTx struct {
	record.Tx
	*deadly
}

func (t deadlyTx) SetSender(device string) error  { t.step(); return t.Tx.SetSender(device) }
func (t deadlyTx) PutRun(row record.RunRow) error { t.step(); return t.Tx.PutRun(row) }
func (t deadlyTx) AddRecord(run string, seq int64, bytes []byte, hash record.Hash) error {
	t.step()
	return t.Tx.AddRecord(run, seq, bytes, hash)
}
func (t deadlyTx) AddEntry(e record.InstallEntry) error { t.step(); return t.Tx.AddEntry(e) }
func (t deadlyTx) AddSeal(run string, signed []byte) error {
	t.step()
	return t.Tx.AddSeal(run, signed)
}
func (t deadlyTx) DeleteRun(run string) error { t.step(); return t.Tx.DeleteRun(run) }

// ack tells the parent about a record that the writer acknowledged.
func ack(run string, written ...record.Written) {
	for _, w := range written {
		fmt.Printf("%s %d %s\n", run, w.Seq, w.Hash)
	}
}

// steps is a small whole life of a log.
func steps(store *Store) error {
	at, err := strconv.Atoi(os.Getenv(childStep))
	if err != nil {
		return err
	}
	w, err := newWriter(&deadly{store, at}, nil)
	if err != nil {
		return err
	}
	ctx := context.Background()
	if err := start(ctx, w, testRun); err != nil {
		return err
	}
	for i := range 2 {
		written, err := w.Append(ctx, testRun, netEvent(i), netEvent(i))
		if err != nil {
			return err
		}
		ack(testRun, written...)
		beat, err := w.Heartbeat(ctx, testRun)
		if err != nil {
			return err
		}
		ack(testRun, beat)
	}
	end, err := w.End(ctx, testRun, record.End{State: "completed"})
	if err != nil {
		return err
	}
	ack(testRun, end)
	written, err := w.Append(ctx, testRun, netEvent(9))
	if err != nil {
		return err
	}
	ack(testRun, written...)
	fmt.Println("deleting", testRun)
	return w.Delete(ctx, testRun, "admin")
}

// acknowledged reads what a child said. deleting has the run whose deletion had begun.
type acknowledged struct {
	hashes   map[string]map[int64]string
	deleting map[string]bool
}

func (a *acknowledged) read(out []byte) {
	if a.hashes == nil {
		a.hashes, a.deleting = map[string]map[int64]string{}, map[string]bool{}
	}
	lines := bufio.NewScanner(bytes.NewReader(out))
	for lines.Scan() {
		parts := strings.Fields(lines.Text())
		if len(parts) == 2 && parts[0] == "deleting" {
			a.deleting[parts[1]] = true
		}
		if len(parts) != 3 || len(parts[2]) != len("sha384:")+96 {
			continue // the last line can be cut
		}
		seq, _ := strconv.ParseInt(parts[1], 10, 64)
		if a.hashes[parts[0]] == nil {
			a.hashes[parts[0]] = map[int64]string{}
		}
		a.hashes[parts[0]][seq] = parts[2]
	}
}

// survived holds a log against what was acknowledged: every such record is there as it was, and every run
// passes. It gives the runs.
func survived(t *testing.T, store *Store, w *record.Writer, said *acknowledged) []record.RunRow {
	t.Helper()
	var rows []record.RunRow
	there := map[string]map[int64]string{}
	must(t, store.View(t.Context(), func(r record.Reader) error {
		for row, err := range r.Runs() {
			must(t, err)
			rows = append(rows, row)
		}
		for _, row := range rows {
			there[row.ID] = map[int64]string{}
			for stored, err := range r.Records(row.ID, 1) {
				must(t, err)
				there[row.ID][stored.Seq] = record.HashOf(stored.Bytes).String()
			}
		}
		return nil
	}))
	for run, hashes := range said.hashes {
		if there[run] == nil {
			if got := passes(t, w, run); !said.deleting[run] || !got.Deleted {
				t.Errorf("%s was acknowledged and is not there: %+v", run, got)
			}
			continue
		}
		for seq, hash := range hashes {
			if there[run][seq] != hash {
				t.Errorf("%s: record %d was acknowledged and is not there", run, seq)
			}
		}
	}
	for _, row := range rows {
		if len(there[row.ID]) == 0 {
			// Killed between NewRun and Start: there is a run, and it has nothing.
			passes(t, w, row.ID, record.FaultNoStart)
			continue
		}
		passes(t, w, row.ID)
	}
	passes(t, w, "")
	return rows
}

func TestAKillAtEachStep(t *testing.T) {
	folder := t.TempDir()
	step := 1
	for ; ; step++ {
		path := filepath.Join(folder, strconv.Itoa(step)+".db")
		c := child("steps", path, step)
		var complaint bytes.Buffer
		c.Stderr = &complaint
		out, err := c.Output()
		if err != nil && !killed(err) {
			t.Fatalf("step %d: %v: %s", step, err, complaint.Bytes())
		}
		var said acknowledged
		said.read(out)
		store, w := openLog(t, path)
		rows := survived(t, store, w, &said)
		// The log goes on after the kill.
		for _, row := range rows {
			_, err := w.Append(t.Context(), row.ID, netEvent(1))
			must(t, err)
			passes(t, w, row.ID)
		}
		must(t, store.Close())
		if err == nil {
			break
		}
	}
	if step < 40 {
		t.Errorf("only %d steps", step)
	}
	t.Logf("%d steps", step-1)
}

func appendMany(store *Store) error {
	w, err := newWriter(store, nil)
	for i := 0; i < 100 && err == nil; i++ {
		_, err = w.Append(context.Background(), testRun, netEvent(i), netEvent(i))
		if err == nil && i%20 == 0 {
			_, err = w.Heartbeat(context.Background(), testRun)
		}
	}
	return err
}

func TestTwoProcesses(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log.db")
	_, w := openLog(t, path)
	must(t, start(t.Context(), w, testRun))
	var children []*exec.Cmd
	for range 3 {
		c := child("append", path, 0)
		c.Stderr = os.Stderr
		must(t, c.Start())
		children = append(children, c)
	}
	for _, c := range children {
		must(t, c.Wait())
	}
	if got := passes(t, w, testRun); got.Records != 1+3*205 {
		t.Errorf("%d records", got.Records)
	}
}

// limited writes until the system lets the files grow no further, so a write fails in the middle.
func limited(store *Store) error {
	limit := syscall.Rlimit{Cur: 700_000, Max: 700_000}
	if err := syscall.Setrlimit(syscall.RLIMIT_FSIZE, &limit); err != nil {
		return err
	}
	w, err := newWriter(store, nil)
	if err != nil {
		return err
	}
	if err := start(context.Background(), w, testRun); err != nil {
		return err
	}
	failures := 0
	for i := range 2000 {
		written, err := w.Append(context.Background(), testRun, netEvent(i))
		if err != nil {
			if failures++; failures == 20 {
				fmt.Println("failed", failures)
				return nil
			}
			continue
		}
		ack(testRun, written...)
	}
	return fmt.Errorf("no write failed")
}

func TestAWriteThatFailsInTheMiddle(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log.db")
	c := child("limited", path, 0)
	c.Stderr = os.Stderr
	out, err := c.Output()
	must(t, err)
	var said acknowledged
	said.read(out)
	if n := len(said.hashes[testRun]); n < 50 {
		t.Errorf("only %d records before the limit", n)
	}
	store, w := openLog(t, path)
	survived(t, store, w, &said)
	_, err = w.Append(t.Context(), testRun, netEvent(1))
	must(t, err)
	passes(t, w, testRun)
}

func runID(n int) string { return fmt.Sprintf("run_01HZ%022d", n) }

// forever goes on with the log that it finds: records, heartbeats with seals, ends, late records,
// deletions.
func forever(store *Store) error {
	ctx := context.Background()
	w, err := newWriter(store, nil)
	if err != nil {
		return err
	}
	fmt.Println("ready")
	count, live := 0, ""
	err = store.View(ctx, func(r record.Reader) error {
		for entry, err := range r.Entries(record.EntryQuery{Kind: "run-head"}) {
			if err != nil {
				return err
			}
			_ = entry
			count++
		}
		for row, err := range r.Runs() {
			if err != nil {
				return err
			}
			if row.State == "" {
				live = row.ID
				if !row.Started {
					live = ""
				}
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	if live == "" {
		// A run that was made and not started is started now.
		_, err := w.Start(ctx, runID(count), record.Start{HeartbeatSeconds: 600}, record.Actor{Kind: "system", VouchedBy: "cluster"})
		if err == record.ErrNoRun {
			err = start(ctx, w, runID(count))
		}
		if err != nil {
			return err
		}
		live = runID(count)
	}
	for i := 0; ; i++ {
		events := make([]record.Event, 1+rand.IntN(5))
		for n := range events {
			events[n] = netEvent(rand.IntN(5000))
		}
		written, err := w.Observe(ctx, live, events...)
		if err != nil {
			return err
		}
		ack(live, written...)
		if i%4 == 3 {
			beat, err := w.Heartbeat(ctx, live)
			if err != nil {
				return err
			}
			ack(live, beat)
		}
		if i%40 != 39 {
			continue
		}
		end, err := w.End(ctx, live, record.End{State: "completed"})
		if err != nil {
			return err
		}
		ack(live, end)
		if written, err = w.Append(ctx, live, netEvent(7)); err != nil {
			return err
		}
		ack(live, written...)
		if count >= 2 {
			fmt.Println("deleting", runID(count-2))
			if err := w.Delete(ctx, runID(count-2), "admin"); err != nil && err != record.ErrNoRun {
				return err
			}
		}
		count++
		live = runID(count)
		if err := start(ctx, w, live); err != nil {
			return err
		}
	}
}

func TestAProgramThatIsKilled(t *testing.T) {
	seconds := 3
	if text := os.Getenv(killSeconds); text != "" {
		var err error
		seconds, err = strconv.Atoi(text)
		must(t, err)
	}
	path := filepath.Join(t.TempDir(), "log.db")
	var said acknowledged
	kills, seals := 0, 0
	for end := time.Now().Add(time.Duration(seconds) * time.Second); time.Now().Before(end); kills++ {
		c := child("forever", path, 0)
		var out, complaint bytes.Buffer
		c.Stdout, c.Stderr = &out, &complaint
		must(t, c.Start())
		time.Sleep(time.Duration(rand.IntN(600)) * time.Millisecond)
		_ = c.Process.Kill()
		if err := c.Wait(); !killed(err) {
			t.Fatalf("the program ended by itself: %v: %s", err, complaint.Bytes())
		}
		said.read(out.Bytes())
		store, err := Open(path)
		must(t, err)
		w, err := newWriter(store, nil)
		must(t, err)
		survived(t, store, w, &said)
		must(t, store.View(t.Context(), func(r record.Reader) error {
			seals = 0
			for _, err := range r.Seals("", false) {
				seals++
				must(t, err)
			}
			return nil
		}))
		must(t, store.Close())
		if t.Failed() {
			return
		}
	}
	records := 0
	for _, hashes := range said.hashes {
		records += len(hashes)
	}
	t.Logf("%d kills, %d records acknowledged in %d runs, %d deleted, %d seals of the installation log", kills, records, len(said.hashes), len(said.deleting), seals)
}

// After a loss of power the end of the write-ahead log can be cut or hold anything. The log is then one
// that was there after an earlier transaction, never a broken one.
func TestAnEndOfTheFileThatIsLost(t *testing.T) {
	folder := t.TempDir()
	path := filepath.Join(folder, "log.db")
	store, w := openLog(t, path)
	must(t, start(t.Context(), w, testRun))
	for i := range 30 {
		_, err := w.Append(t.Context(), testRun, netEvent(i), netEvent(100*i))
		must(t, err)
	}
	_, err := w.Heartbeat(t.Context(), testRun)
	must(t, err)
	_, err = w.Heartbeat(t.Context(), testRun)
	must(t, err)
	main, err := os.ReadFile(path)
	must(t, err)
	wal, err := os.ReadFile(path + "-wal")
	must(t, err)
	must(t, store.Close())
	lengths := map[int]bool{}
	chance := rand.New(rand.NewPCG(1, 2))
	for i := range 120 {
		broken := bytes.Clone(wal)
		at := 32 + chance.IntN(len(wal)-32)
		if i%2 == 0 {
			broken = broken[:at]
		} else {
			for n := at; n < min(at+4096, len(broken)); n++ {
				broken[n] = byte(chance.Uint32())
			}
		}
		copied := filepath.Join(folder, fmt.Sprintf("copy%d.db", i))
		must(t, os.WriteFile(copied, main, 0o600))
		must(t, os.WriteFile(copied+"-wal", broken, 0o600))
		again, err := Open(copied)
		must(t, err)
		reader, err := newWriter(again, nil)
		must(t, err)
		got, err := reader.Check(t.Context(), testRun)
		must(t, err)
		if got.Records == 0 {
			// The run itself was in the part that is lost.
			got.Faults = nil
		}
		if len(got.Faults) > 0 {
			t.Errorf("copy %d: %v", i, got.Faults)
		}
		passes(t, reader, "")
		lengths[got.Records] = true
		must(t, again.Close())
	}
	if len(lengths) < 10 {
		t.Errorf("the copies end at %v", lengths)
	}
}
