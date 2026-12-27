package recordsqlite

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

const testRun = "run_01HZ0000000000000000000000"

// testKeys reads the keys of the vectors. They are for tests and guard nothing.
func testKeys() ([]record.Signer, error) {
	data, err := os.ReadFile("../../tests/fixtures/record-vectors/test-keys.json")
	if err != nil {
		return nil, err
	}
	var file struct {
		Keys []struct {
			Seed []byte `json:"ml_dsa_87_seed"`
			P384 []byte `json:"p384_private_key"`
		} `json:"keys"`
	}
	if err := json.Unmarshal(data, &file); err != nil {
		return nil, err
	}
	first, err := record.NewSigner(record.AlgMLDSA87, file.Keys[0].Seed)
	second, err2 := record.NewSigner(record.AlgECDSAP384, file.Keys[0].P384)
	return []record.Signer{first, second}, errors.Join(err, err2)
}

func newWriter(store record.Store, change func(*record.WriterOptions)) (*record.Writer, error) {
	signers, err := testKeys()
	if err != nil {
		return nil, err
	}
	options := record.WriterOptions{Store: store, SealEvery: 2, Keys: func() ([]record.Signer, error) { return signers, nil }}
	if change != nil {
		change(&options)
	}
	return record.NewWriter(context.Background(), options)
}

func must(t testing.TB, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func openLog(t testing.TB, path string) (*Store, *record.Writer) {
	t.Helper()
	store, err := Open(path)
	must(t, err)
	t.Cleanup(func() { _ = store.Close() })
	w, err := newWriter(store, nil)
	must(t, err)
	return store, w
}

func netEvent(i int) record.Event {
	return record.Event{Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok", Summary: fmt.Sprint("GET ", i),
		Attrs: record.ObjectValue(record.Field("text", record.TextValue(strings.Repeat("x", i%3000))))}
}

func start(ctx context.Context, w *record.Writer, run string) error {
	err := w.NewRun(ctx, run)
	if err == nil {
		_, err = w.Start(ctx, run, record.Start{HeartbeatSeconds: 600, NoPolicy: true}, record.Actor{Kind: "system", VouchedBy: "cluster"})
	}
	return err
}

// passes checks a run and gives its verdict. A fault that is not in allowed fails the test.
func passes(t testing.TB, w *record.Writer, run string, allowed ...record.FaultKind) record.Verdict {
	t.Helper()
	got, err := w.Check(context.Background(), run)
	must(t, err)
	for _, fault := range got.Faults {
		if !slices.Contains(allowed, fault.Kind) {
			t.Errorf("%s: %s at %v: %s", run, fault.Kind, fault.Place, fault.Detail)
		}
	}
	return got
}

func TestALogInAFile(t *testing.T) {
	ctx, path := t.Context(), filepath.Join(t.TempDir(), "a log ?&%#.db")
	store, w := openLog(t, path)
	must(t, start(ctx, w, testRun))
	for i := range 50 {
		_, err := w.Append(ctx, testRun, netEvent(i), netEvent(i))
		must(t, err)
		if i%10 == 0 {
			_, err = w.Heartbeat(ctx, testRun)
			must(t, err)
		}
	}
	must(t, store.Close())
	store, again := openLog(t, path)
	if again.Sender() != w.Sender() || again.Sender() == "" {
		t.Error("the log has another sender after it was opened again")
	}
	_, err := again.End(ctx, testRun, record.End{State: "completed"})
	must(t, err)
	must(t, again.Lose(ctx, testRun, record.Loss{What: "row", Count: 1, Reason: "full"}))
	if got := passes(t, again, testRun); got.Records != 108 || *got.SealedThrough != 108 {
		t.Errorf("got %d records", got.Records)
	}
	var file bytes.Buffer
	_, err = again.Export(ctx, testRun, &file, false)
	must(t, err)
	export, err := record.ReadExport(file.Bytes())
	must(t, err)
	if got := export.Verify(record.PolicyHybrid); !got.Passed() || got.Records != 108 {
		t.Errorf("the file: %v", got.Faults)
	}
	must(t, again.Delete(ctx, testRun, "admin"))
	if got := passes(t, again, testRun); !got.Deleted || len(got.Warnings) > 0 {
		t.Errorf("got %+v", got)
	}
	passes(t, again, "")
	names, err := filepath.Glob(filepath.Join(filepath.Dir(path), "*"))
	must(t, err)
	for _, name := range names {
		info, err := os.Stat(name)
		must(t, err)
		if info.Mode().Perm() != 0o600 {
			t.Errorf("%s has the rights %o", name, info.Mode().Perm())
		}
	}
	must(t, store.View(ctx, func(r record.Reader) error {
		if err := r.(record.Tx).SetSender("x"); err == nil {
			t.Error("a reader wrote")
		}
		return nil
	}))
}

// Every connection has the settings that make a commit durable, also one that is opened later.
func TestTheSettingsHold(t *testing.T) {
	ctx := t.Context()
	store, _ := openLog(t, filepath.Join(t.TempDir(), "log.db"))
	check := func(s *session) {
		for name, want := range map[string]string{"journal_mode": "wal", "synchronous": "2", "fullfsync": "1", "checkpoint_fullfsync": "1", "secure_delete": "1"} {
			var got string
			must(t, s.conn.QueryRowContext(ctx, "PRAGMA "+name).Scan(&got))
			if got != want {
				t.Errorf("%s is %s", name, got)
			}
		}
	}
	for range 2 {
		must(t, store.transaction(ctx, func(s *session) error { check(s); return nil }))
		must(t, store.writer.close())
		store.writer = nil
		store.write.SetMaxIdleConns(0) // the next one is new
	}
}

func TestAnotherFileIsRefused(t *testing.T) {
	ctx, folder := t.Context(), t.TempDir()
	path := filepath.Join(folder, "log.db")
	store, _ := openLog(t, path)
	must(t, store.transaction(ctx, func(s *session) error { return s.exec(fmt.Sprint("PRAGMA user_version = ", version+1)) }))
	must(t, store.Close())
	if _, err := Open(path); err == nil || !strings.Contains(err.Error(), fmt.Sprint("form ", version+1, "")) {
		t.Errorf("a newer form: %v", err)
	}
	other := filepath.Join(folder, "other.db")
	db, err := Open(other)
	must(t, err)
	must(t, db.transaction(ctx, func(s *session) error { return s.exec("PRAGMA application_id = 7") }))
	must(t, db.Close())
	if _, err := Open(other); err == nil {
		t.Error("a database of something else was taken")
	}
	text := filepath.Join(folder, "text")
	must(t, os.WriteFile(text, bytes.Repeat([]byte("no database "), 1000), 0o600))
	if _, err := Open(text); err == nil {
		t.Error("a text was taken")
	}
	if _, err := Open(filepath.Join(folder, "no", "log.db")); err == nil {
		t.Error("a folder that is not there")
	}
}

// The tables refuse what no writer may do.
func TestTheTablesHold(t *testing.T) {
	ctx := t.Context()
	store, w := openLog(t, filepath.Join(t.TempDir(), "log.db"))
	must(t, start(ctx, w, testRun))
	_, err := w.End(ctx, testRun, record.End{State: "completed"})
	must(t, err)
	hash := "zeroblob(48)"
	for _, text := range []string{
		"UPDATE records SET bytes = x'00'", "DELETE FROM records", "DELETE FROM runs", "UPDATE install SET ts = 1", "DELETE FROM install",
		"UPDATE seals SET body = x'00'", "DELETE FROM seals",
		"INSERT INTO records (run, seq, hash, bytes) VALUES (1, 4, " + hash + ", x'00')",
		"INSERT INTO records (run, seq, hash, bytes) VALUES (1, 2, " + hash + ", x'00')",
		"INSERT INTO records (run, seq, hash, bytes) VALUES (9, 1, " + hash + ", x'00')",
		"INSERT INTO records (run, seq, hash, bytes) VALUES (1, 3, " + hash + ", zeroblob(32769))",
		"INSERT INTO install (id, kind, ts, hash, prev, body) VALUES (9, 'loss', 1, " + hash + ", " + hash + ", x'00')",
	} {
		if err := store.transaction(ctx, func(s *session) error { return s.exec(text) }); err == nil {
			t.Errorf("taken: %s", text)
		}
	}
	passes(t, w, testRun)
}

func TestATransactionThatDoesNotEnd(t *testing.T) {
	store, w := openLog(t, filepath.Join(t.TempDir(), "log.db"))
	must(t, start(t.Context(), w, testRun))
	broken := errors.New("broken")
	for name, f := range map[string]func(record.Tx) error{
		"an error":   func(tx record.Tx) error { return errors.Join(tx.PutRun(record.RunRow{ID: "x"}), broken) },
		"a rollback": func(tx record.Tx) error { return errors.Join(tx.(*session).exec("ROLLBACK"), broken) },
	} {
		if err := store.Update(t.Context(), f); !errors.Is(err, broken) {
			t.Errorf("%s: %v", name, err)
		}
	}
	func() {
		defer func() { _ = recover() }()
		_ = store.Update(t.Context(), func(tx record.Tx) error { must(t, tx.PutRun(record.RunRow{ID: "x"})); panic("x") })
	}()
	ctx, cancel := context.WithCancel(t.Context())
	err := store.Update(ctx, func(tx record.Tx) error { cancel(); return tx.PutRun(record.RunRow{ID: "x"}) })
	if !errors.Is(err, context.Canceled) {
		t.Errorf("got %v", err)
	}
	must(t, store.View(t.Context(), func(r record.Reader) error {
		if _, there, err := r.Run("x"); there || err != nil {
			t.Errorf("something of a failed transaction is there (%v)", err)
		}
		return nil
	}))
	_, err = w.Append(t.Context(), testRun, netEvent(1))
	must(t, err)
	passes(t, w, testRun)
}

// Two stores on one file are what two processes are to SQLite. Real processes are in crash_test.go.
func TestManyWriters(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log.db")
	_, w := openLog(t, path)
	_, other := openLog(t, path)
	must(t, start(t.Context(), w, testRun))
	var group sync.WaitGroup
	const each = 60
	for i := range 6 {
		group.Go(func() {
			mine := []*record.Writer{w, other}[i%2]
			for n := range each {
				if _, err := mine.Append(context.Background(), testRun, netEvent(n), netEvent(n)); err != nil {
					t.Error(err)
				}
				if n%15 == 0 {
					if _, err := mine.Heartbeat(context.Background(), testRun); err != nil {
						t.Error(err)
					}
					passes(t, other, testRun)
				}
			}
		})
	}
	group.Wait()
	if got := passes(t, w, testRun); got.Records != 1+6*each*2+6*4 {
		t.Errorf("%d records", got.Records)
	}
}

func TestAFullDisk(t *testing.T) {
	ctx := t.Context()
	store, w := openLog(t, filepath.Join(t.TempDir(), "log.db"))
	must(t, start(ctx, w, testRun))
	limit := func(pages int) {
		must(t, store.transaction(ctx, func(s *session) error {
			_, err := s.conn.ExecContext(ctx, fmt.Sprint("PRAGMA max_page_count = ", pages))
			return err
		}))
	}
	limit(60)
	last, failures := int64(1), 0
	for i := range 400 {
		written, err := w.Append(ctx, testRun, netEvent(2000), netEvent(2500), netEvent(i))
		if err == nil {
			last = written[2].Seq
			continue
		}
		if !IsFull(err) || errors.Is(err, record.ErrRefused) {
			t.Fatalf("got %v", err)
		}
		failures++
	}
	if failures == 0 {
		t.Fatal("the disk never was full")
	}
	if got := passes(t, w, testRun); int64(got.Records) != last {
		t.Errorf("%d records, and %d were acknowledged", got.Records, last)
	}
	limit(1 << 20)
	must(t, w.Lose(ctx, testRun, record.Loss{What: "row", Count: int64(failures), Reason: "the disk was full"}))
	_, err := w.End(ctx, testRun, record.End{State: "failed"})
	must(t, err)
	if got := passes(t, w, testRun); int64(got.Records) != last+2 || got.Losses["row"] != 1 {
		t.Errorf("got %+v", got)
	}
}
