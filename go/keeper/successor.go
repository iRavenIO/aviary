package keeper

import (
	"cmp"
	"context"
	"crypto/rand"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// Succeed is the whole work of a keeper that comes after another one of the same run. It starts no program and no
// helper: the way out of the machine was guarded by the keeper that is gone, and the guest has ended the program with
// the link to it. It fetches the files that were asked for from the machine, if that still waits, and writes the end of
// the run into the core's log, once. What only the last keeper had is lost with it; the core says so by itself when it
// hears of the new number.
func Succeed(ctx context.Context, cfg Config) (run.Run, error) {
	r := cfg.Run
	r.State, r.WaitingFor = run.Interrupted, nil
	r.End = &run.End{Reason: run.EndKeeperLost}
	was, err := succeed(ctx, cfg)
	if reason := run.EndReason(was.EndReason); was.EndReason != "" {
		// The last keeper wrote the end, and only its message is lost. The exit status is not in what the core says.
		r.State, r.End.Reason = run.State(was.EndState), reason
		if r.State == run.Failed {
			r.Failure = &run.Failure{Code: failures[reason], Message: "The run failed, as its log says."}
		}
	}
	r.StateSince = run.Time{Time: time.Now().UTC().Truncate(time.Millisecond)}
	r.EndedAt = r.StateSince
	if cfg.Listener != nil {
		_ = cfg.Listener.Close()
	}
	if cfg.Walls.Reports != nil {
		_ = cfg.Walls.Reports.Close()
	}
	return r, err
}

// failures are the codes of the ends that a failed run can have.
var failures = map[run.EndReason]run.Code{run.EndNotSupplied: "not_supplied", run.EndNotStarted: "start_failed", run.EndMachineLost: "machine_lost"}

// succeed gives the core's word about a run that had its end already.
func succeed(ctx context.Context, cfg Config) (intake.Welcome, error) {
	var none intake.Welcome
	if cfg.Number < 2 || cfg.Core == nil {
		return none, errors.New("keeper: only a later keeper ends a run in this way")
	}
	if cfg.Walls.Reports != nil {
		_ = cfg.Walls.Reports.Close() // nobody is expected there
	}
	cfg.Limits.ResultBytes = min(cfg.Limits.ResultBytes, cfg.room())
	var name [16]byte
	if _, err := rand.Read(name[:]); err != nil {
		return none, err
	}
	s := &successor{cfg: cfg, spool: hex.EncodeToString(name[:])}
	if err := s.insist(ctx, func(context.Context) error { return nil }); err != nil {
		return none, err
	}
	var last intake.Item
	switch s.first.State {
	case intake.RunEnded:
		return *s.first, nil
	case intake.RunNew: // no start marker, so no files and no end marker either
		last = intake.Item{Kind: intake.ItemInterrupt}
	default:
		text := "Run ended: its keeper was lost"
		missing, err := s.collect(ctx)
		if err != nil {
			return none, err
		}
		if len(missing) > 0 {
			text += ". Not collected: " + strings.Join(missing, ", ")
		}
		if slices.Contains(missing, string(run.PartChanges)) && !s.kept.IsZero() {
			text += ". The changes of " + s.kept.Format(time.RFC3339) + " are kept"
		}
		last = intake.Item{Kind: intake.ItemEnd, End: record.End{
			State: string(run.Interrupted), Reason: string(run.EndKeeperLost), Summary: text,
			Actor: &record.Actor{Kind: "system", VouchedBy: cfg.Run.CreatedBy.VouchedBy},
		}}
	}
	items := []intake.Item{last}
	if last.Kind == intake.ItemEnd {
		// What the last keeper had written and not sent is gone with it, and nobody can say whether there was any.
		items = []intake.Item{{Kind: intake.ItemLoss, Loss: &record.Loss{What: "batch", Count: 1, Reason: "the keeper was lost, with what it had not sent"}}, last}
	}
	for i, item := range items { // the core takes each of them alone
		if err := s.insist(ctx, func(ctx context.Context) error {
			ctx, cancel := context.WithTimeout(ctx, askWait)
			defer cancel()
			_, err := cfg.Core.Send(ctx, intake.Batch{Spool: s.spool, First: int64(i + 1), Items: []intake.Item{item}})
			return err
		}); err != nil {
			return none, err
		}
	}
	return none, nil
}

type successor struct {
	cfg   Config
	spool string
	first *intake.Welcome // the core's first answer
	kept  time.Time       // of the last checkpoint; zero: there is none
}

// insist tries until the core answers for good. Each try begins with a hello: the core may have started anew. It knows
// the spool and the position again, so that nothing is written twice.
func (s *successor) insist(ctx context.Context, do func(context.Context) error) error {
	try := func() error {
		one, cancel := context.WithTimeout(ctx, askWait)
		defer cancel()
		w, err := s.cfg.Core.Hello(one, intake.Hello{Spool: s.spool})
		if err != nil {
			return err
		}
		if s.first == nil {
			s.first = &w
		}
		return do(ctx)
	}
	for wait := 100 * time.Millisecond; ; wait = min(2*wait, mostWait) {
		err := try()
		var f *intake.Fault
		if err == nil || errors.As(err, &f) && f.Code != intake.CodeUnavailable && f.Code != intake.CodeBusy && f.Code != intake.CodeHello {
			return err
		}
		select {
		case <-time.After(wait):
		case <-ctx.Done():
			return fmt.Errorf("keeper: the core does not have the end of the run: %w", errors.Join(ctx.Err(), err))
		}
	}
}

// collect gives the files of the run to the core and names the parts that it did not get. An error is only for a core
// that does not take the end either.
func (s *successor) collect(ctx context.Context) ([]string, error) {
	want := run.Wanted(s.cfg.Request)
	var missing []string
	if *want.Changes {
		missing = append(missing, string(run.PartPatch), string(run.PartChanges))
	}
	if len(want.Outputs) > 0 {
		missing = append(missing, string(run.PartOutputs))
	}
	if len(missing) == 0 {
		return nil, nil
	}
	if s.cfg.Limits.ResultBytes <= 0 {
		return missing, nil // the volume has no room, and the end is worth more than the files
	}
	var there []intake.File
	if err := s.insist(ctx, func(ctx context.Context) (err error) {
		one, cancel := context.WithTimeout(ctx, askWait)
		defer cancel()
		there, err = s.cfg.Core.Files(one)
		return err
	}); err != nil {
		return nil, err
	}
	for _, f := range there {
		if at, is := f.Checkpoint(); is {
			s.kept = at
		}
	}
	if slices.ContainsFunc(there, func(f intake.File) bool { return f.Kind == "result" && f.Name == ResultFile }) {
		return nil, nil // the last keeper had finished with the files
	}
	dir, err := os.MkdirTemp(s.cfg.Dir, "later-")
	if errors.Is(err, os.ErrNotExist) {
		if err = os.MkdirAll(s.cfg.Dir, 0o700); err == nil {
			dir, err = os.MkdirTemp(s.cfg.Dir, "later-")
		}
	}
	if err != nil {
		return missing, nil // the end is worth more than the files
	}
	defer func() { _ = os.RemoveAll(dir) }()

	got := run.Result{RunID: s.cfg.Run.ID, FromMachine: true, Parts: []run.ResultPart{}} // never complete: the output is lost
	left := s.cfg.Limits.ResultBytes
	_ = s.fetch(ctx, dir, want, func(name run.PartName, r io.Reader) error {
		path := filepath.Join(dir, string(name))
		part, err := keep(path, name, r, left)
		if err != nil {
			return err
		}
		left -= part.Bytes
		if err := s.put(ctx, string(name), path); err != nil {
			return err
		}
		got.Parts = append(got.Parts, part)
		missing = slices.DeleteFunc(missing, func(m string) bool { return m == string(name) })
		return nil
	})
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	got.CollectedAt = run.Time{Time: time.Now().UTC().Truncate(time.Millisecond)}
	path := filepath.Join(dir, ResultFile)
	if err := writeJSON(path, got); err == nil {
		_ = s.put(ctx, ResultFile, path) // it comes last: it says that there is a result
	}
	return missing, nil
}

func (s *successor) put(ctx context.Context, name, path string) error {
	return s.insist(ctx, func(ctx context.Context) error {
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		defer func() { _ = f.Close() }()
		_, err = putFile(ctx, s.cfg.Core, "result", name, f, func() {})
		return err
	})
}

// fetch waits for the machine and takes its files. Without a machine that had another keeper it gets nothing.
func (s *successor) fetch(ctx context.Context, dir string, want run.ResultRequest, put func(run.PartName, io.Reader) error) error {
	if s.cfg.Listener == nil {
		return errors.New("keeper: no way for the machine to come")
	}
	l, err := link.Keeper(link.Config{Identity: s.cfg.Identity, Peer: s.cfg.Guest, Resume: s.cfg.Resume})
	if err != nil {
		return err
	}
	m := newMachine(l, machineConfig{
		drops: func(uint64) {}, stdout: io.Discard, stderr: io.Discard, outputLost: func(error) {},
		files: newMachineFiles(l, dir, s.cfg.Limits, 0),
	})
	// The end in order is also what tells the guest that nobody else will come.
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = m.Close(ctx)
	}()
	go func() { _ = l.Serve(s.cfg.Listener) }()
	waiting, enough := context.WithTimeout(ctx, cmp.Or(s.cfg.TakeOver, 2*time.Minute))
	defer enough()
	if err := m.Left(waiting); err != nil {
		return err
	}
	return m.Collect(ctx, want, put)
}

// keep writes a part to a file and says what it is. It takes no more than left bytes.
func keep(path string, name run.PartName, r io.Reader, left int64) (run.ResultPart, error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return run.ResultPart{}, err
	}
	sum := sha512.New384()
	n, err := io.Copy(io.MultiWriter(f, sum), io.LimitReader(r, left+1))
	if n > left {
		err = errQuota
	}
	if err := errors.Join(err, f.Close()); err != nil {
		_ = os.Remove(path) // the other parts need the room
		return run.ResultPart{}, err
	}
	return run.ResultPart{Part: name, Bytes: n, Digest: "sha384:" + hex.EncodeToString(sum.Sum(nil))}, nil
}
