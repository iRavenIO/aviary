package record

import (
	"context"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"io"
	"iter"
	"time"
)

// entry adds an entry to the installation log. run is empty when it is about none.
func (b *batch) entry(kind, run string, ts int64, members ...Member) error {
	last, there, err := b.tx.LastEntry()
	if err != nil {
		return err
	}
	var prev Hash
	if there {
		var ok bool
		if prev, ok = ParseHash(last.Hash); !ok {
			return errors.New("record: the newest entry of the installation log has no hash")
		}
	}
	var about *string
	if run != "" {
		about = &run
	}
	made, err := MakeInstallEntry(last.ID+1, ts, kind, about, prev, members...)
	if err != nil {
		return err
	}
	return b.tx.AddEntry(made)
}

// NotePolicy says in the installation log which policy holds from now on. Nil: none.
func (w *Writer) NotePolicy(ctx context.Context, policy *Policy) error {
	members := []Member{Field("policy", TextValue("none"))}
	if policy != nil {
		members = []Member{Field("policy", TextValue("active")), Field("id", TextValue(policy.ID)),
			Field("version", TextValue(policy.Version)), Field("source", TextValue(policy.Source)),
			Field("sha384", TextValue(policy.SHA384))}
	}
	return w.update(ctx, func(b *batch) error { return b.entry("policy", "", b.now, members...) })
}

// NoteExpired says that files of a run were taken away because their time was over. The entry names the run as a member
// and is no entry of the run: an export of the run would otherwise have everything that came before it.
func (w *Writer) NoteExpired(ctx context.Context, run, what string, files, bytes int64) error {
	return w.update(ctx, func(b *batch) error {
		return b.entry("content-expired", "", b.now, Field("run", TextValue(run)), Field("what", TextValue(what)),
			Field("files", WholeValue(files)), Field("bytes", WholeValue(bytes)))
	})
}

// NoteRemoved says that somebody had the results of a run removed before their time. authorisedBy names the right and not a
// person. said is a digest that stands for who it was. Like [Writer.NoteExpired] it is no entry of the run.
func (w *Writer) NoteRemoved(ctx context.Context, run, authorisedBy, said string, files, bytes int64) error {
	return w.update(ctx, func(b *batch) error {
		return b.entry("results-removed", "", b.now, Field("run", TextValue(run)), Field("authorisedBy", TextValue(authorisedBy)),
			Field("said", TextValue(said)), Field("files", WholeValue(files)), Field("bytes", WholeValue(bytes)))
	})
}

// Delete takes the records of an ended run away and leaves a tombstone, with a seal over it, in one
// transaction. authorisedBy names the right, not a person. The seals of the run stay: they are held
// against the tombstone. The caller deletes the bodies of the run afterwards.
//
// Without keys the run is deleted too, and the installation log says that no seal covers it yet.
func (w *Writer) Delete(ctx context.Context, run, authorisedBy string) error {
	if authorisedBy == "" {
		return refuse("a deletion names the right that allows it")
	}
	return w.update(ctx, func(b *batch) error {
		row, there, err := b.tx.Run(run)
		switch {
		case err != nil:
			return err
		case !there:
			return ErrNoRun
		case !row.ended():
			return ErrRunLives
		}
		claim, err := b.claim(run)
		if err != nil {
			return err
		}
		members := append(claim, Field("runId", TextValue(run)), Field("authorisedBy", TextValue(authorisedBy)))
		if err := b.entry(entryTombstone, run, b.now, members...); err != nil {
			return err
		}
		if err := b.tx.DeleteRun(run); err != nil {
			return err
		}
		b.forget(run)
		why := b.why
		if why == "" {
			if why, err = b.sealInstall(false); err != nil {
				return err
			}
		}
		if why == "" {
			return nil
		}
		return b.noteUnsealed(run, why)
	})
}

// Check gives the verdict on a run of this log, or with an empty run on the installation log alone. The
// keys are the ones of the writer and the ones that the installation log names, so the verdict says that
// the log fits together. Whoever wants to know whose log it is compares [Verdict.SignedBy].
func (w *Writer) Check(ctx context.Context, run string) (Verdict, error) {
	var out Verdict
	err := w.Store.View(ctx, func(r Reader) error {
		checked, err := w.checked(r, run)
		out = checked.verdict
		return err
	})
	if err != nil {
		return Verdict{}, err
	}
	return out, nil
}

// checkedRun is a run as it stands in the store, with its verdict.
type checkedRun struct {
	log     Log
	keys    []PublicKey
	live    bool
	now     int64
	verdict Verdict
}

func (w *Writer) checked(r Reader, run string) (checkedRun, error) {
	var failed error
	out := checkedRun{now: w.Clock()}
	out.log = Log{RunID: run, DeviceID: w.device, Database: true, WholeInstall: true, Policy: w.Policy,
		Runs: map[string]bool{}, Records: records(r, run, &failed)}
	for row := range values(r.Runs(), &failed) {
		out.log.Runs[row.ID] = true
		if row.ID == run && !row.ended() {
			out.live, out.log.LiveAt = true, out.now
		}
	}
	for entry := range values(r.Entries(EntryQuery{}), &failed) {
		out.log.Install = append(out.log.Install, entry)
	}
	for _, chain := range []string{run, ""} {
		for signed := range values(r.Seals(chain, false), &failed) {
			out.log.Seals = append(out.log.Seals, signed)
		}
		if run == "" {
			break
		}
	}
	if failed != nil {
		return checkedRun{}, failed
	}
	out.keys = w.namedKeys(out.log.Install)
	out.log.Keys = KeysOf(out.keys...)
	out.verdict = out.log.Verify()
	return out, failed
}

// records goes over a run for [Log]. A run without a name has none.
func records(r Reader, run string, failed *error) iter.Seq[Stored] {
	return func(yield func(Stored) bool) {
		if run == "" {
			return
		}
		for stored := range values(r.Records(run, 1), failed) {
			stored.Compare = stored.sameSeq
			if !yield(stored.Stored) {
				return
			}
		}
	}
}

// namedKeys gives the keys that sign now and then the ones of the entries key-made.
func (w *Writer) namedKeys(entries []InstallEntry) []PublicKey {
	var out []PublicKey
	known := map[string]bool{}
	add := func(key PublicKey) {
		if !known[key.id] {
			known[key.id] = true
			out = append(out, key)
		}
	}
	if w.Keys != nil {
		if signers, err := w.Keys(); err == nil {
			for _, signer := range signers {
				add(signer.Public())
			}
		}
	}
	for _, entry := range entries {
		if entry.Kind != entryKeyMade {
			continue
		}
		body, _ := Parse(entry.Body, MaxLine)
		alg, _ := body.Get("alg").Text()
		raw, _ := base64Of(body.Get("public_key"))
		if key, err := NewPublicKey(alg, raw); err == nil {
			add(key)
		}
	}
	return out
}

// Exported is a file that was written.
type Exported struct {
	// Digest is "sha384:" and the hex of the file, as the installation log has it.
	Digest string
	// Verdict on the run just before.
	Verdict Verdict
	// Unsealed is why the newest record has no seal of this export, or empty.
	Unsealed string
}

// Export writes the file of one run, by section 10 of the contract. It seals the run and the installation
// log first, because a person asked for the file, and goes on when that cannot be. A live run, and one
// with a fault, is written by force only. When the whole file was written, the installation log gets its
// digest; when Export fails, what w has is no export.
func (w *Writer) Export(ctx context.Context, run string, to io.Writer, force bool) (Exported, error) {
	var out Exported
	switch err := w.sealNow(ctx, run, true, false); {
	case errors.Is(err, ErrNotSealed):
		out.Unsealed = err.Error()
	case err != nil:
		return out, err
	}
	digest := sha512.New384()
	err := w.Store.View(ctx, func(r Reader) error {
		checked, err := w.checked(r, run)
		if err != nil {
			return err
		}
		out.Verdict = checked.verdict
		var failed error
		content := ExportContent{RunID: run, DeviceID: w.device, Records: records(r, run, &failed), Keys: checked.keys,
			Seals: checked.log.Seals, Install: checked.log.Install, Live: checked.live,
			VerifiedAt: time.UnixMicro(checked.now), Faults: checked.verdict.Faults, Force: force}
		if err := content.Write(io.MultiWriter(to, digest)); err != nil {
			return err
		}
		return failed
	})
	if err != nil {
		return out, err
	}
	out.Digest = hashName + hex.EncodeToString(digest.Sum(nil))
	return out, w.update(ctx, func(b *batch) error {
		return b.entry("export", run, b.now, Field("file_sha384", TextValue(out.Digest)))
	})
}
