package core

import (
	"bytes"
	"cmp"
	"context"
	"crypto/sha256"
	"crypto/sha512"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/core/crypt"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
)

// kindBody is the kind of an object that no caller can name as a file.
const kindBody = "body"

// mostFiles is the most files with a name that a run may have. A name is found by opening the list.
const mostFiles = 4096

// mostNames is the most bytes that the list of the files of a run may take in an answer.
const mostNames = 7 << 20

// listed gives the most that a file takes in the list: a quotation mark in a name becomes two bytes there.
func listed(name string) int { return 2*len(name) + 256 }

func newRunKey() []byte { return crypt.NewKey() }

// What a wrapped secret is bound to. So the key of one run, or the content of one object, put in the place of
// another does not open.
func runKeyText(run string) string          { return "aviary-store/v1 run " + run }
func contentText(run, object string) string { return "aviary-store/v1 content " + run + " " + object }
func originText(run string) string          { return "aviary-store/v1 origin " + run }
func shownText(run string) string           { return "aviary-store/v1 shown " + run }
func aboutText(run, object string) string   { return "aviary-store/v1 about " + run + " " + object }

var errDamaged = errors.New("core: an object of the store is damaged, or is not the one that belongs there")

func isSHA256(name string) bool {
	return len(name) == 64 && !strings.ContainsFunc(name, func(c rune) bool { return (c < '0' || c > '9') && (c < 'a' || c > 'f') })
}

// objectPath is where an object lies. The id was made by this program. One that has another form was put into the
// list by somebody else, and leads nowhere.
func (c *Core) objectPath(id string) string {
	if !isID(id) {
		return c.path(dirObjects, "none", "none")
	}
	return c.path(dirObjects, id[:2], id)
}

func isID(id string) bool { return len(id) == 32 && isSHA256(id+id) }

func (c *Core) runKey(run string) (crypt.Key, runRow, error) {
	row, there, err := c.state.run(run)
	switch {
	case err != nil:
		return crypt.Key{}, row, err
	case !there || row.going:
		return crypt.Key{}, row, errGone
	}
	key, err := c.keyOf(row)
	return key, row, err
}

func (c *Core) keyOf(row runRow) (crypt.Key, error) {
	raw, err := c.wrap.Unwrap(row.key, runKeyText(row.id))
	if err != nil {
		return crypt.Key{}, fmt.Errorf("core: the key of the run: %w", err)
	}
	defer clear(raw)
	return crypt.OpenKey(raw)
}

// object is an entry of the list.
type object struct {
	id     string
	stored int64
	key    []byte
	intake.File
	sha256 string
}

func aboutOf(f intake.File, short string) ([]byte, error) {
	return record.ObjectValue(record.Field("kind", record.TextValue(f.Kind)), record.Field("name", record.TextValue(f.Name)),
		record.Field("size", record.WholeValue(f.Size)), record.Field("sha256", record.TextValue(short)),
		record.Field("sha384", record.TextValue(f.SHA384)), record.Field("by_kind", record.TextValue(f.By.Kind)),
		record.Field("by", record.TextValue(f.By.ID)), record.Field("by_vouched", record.TextValue(f.By.VouchedBy))).Canonical()
}

const objectColumns = "SELECT id, sha256, stored, key, about FROM objects"

type querier interface {
	Query(text string, values ...any) (*sql.Rows, error)
}

// objects opens entries of the list. An entry that was changed, or is of another run or object, is an error: a
// list with a hole would look like a whole one.
func objects(db querier, key crypt.Key, run, where string, values ...any) ([]object, error) {
	rows, err := db.Query(objectColumns+" WHERE "+where, values...)
	if err != nil {
		return nil, err
	}
	defer func() { _ = rows.Close() }()
	var out []object
	for rows.Next() {
		var o object
		var column string
		var about []byte
		if err := rows.Scan(&o.id, &column, &o.stored, &o.key, &about); err != nil {
			return nil, err
		}
		text, err := key.Unwrap(about, aboutText(run, o.id))
		if err != nil {
			return nil, errDamaged
		}
		value, err := record.Parse(text, record.MaxLine)
		if err != nil {
			return nil, errDamaged
		}
		o.Kind, _ = value.Get("kind").Text()
		o.Name, _ = value.Get("name").Text()
		o.SHA384, _ = value.Get("sha384").Text()
		o.sha256, _ = value.Get("sha256").Text()
		o.Size, _ = value.Get("size").Whole()
		o.By.Kind, _ = value.Get("by_kind").Text()
		o.By.ID, _ = value.Get("by").Text()
		o.By.VouchedBy, _ = value.Get("by_vouched").Text()
		if (o.Kind == kindBody) != (column != "") || column != "" && column != o.sha256 {
			return nil, errDamaged
		}
		out = append(out, o)
	}
	return out, rows.Err()
}

// bodyDigest gives the SHA-384 of a body that is there.
func (c *Core) bodyDigest(run, short string) (string, bool, error) {
	key, _, err := c.runKey(run)
	if err != nil {
		return "", false, err
	}
	found, err := objects(c.state.db, key, run, "run = ? AND sha256 = ?", run, short)
	if err != nil || len(found) == 0 {
		return "", false, err
	}
	return found[0].SHA384, true, nil
}

// errSender is an error of whoever gives the content, not of the store.
type errSender struct{ error }

func (e errSender) Unwrap() error { return e.error }

// writing is an object on its way to the disk.
type writing struct {
	core   *Core
	run    string
	file   *os.File
	asks   bool
	stored int64
}

func (w *writing) Write(data []byte) (int, error) {
	if err := w.core.alive(); err != nil {
		return 0, err
	}
	n := int64(len(data))
	if w.asks {
		if err := w.core.take(w.run, n); err != nil {
			return 0, err
		}
		w.stored += n
	}
	return w.file.Write(data)
}

// store encrypts a content into a new object and enters it into the list. want is the SHA-256 it must have, or
// empty. asks says that the quota holds; the parts of a record that moved out of it are written whatever the
// quota says. note, when it is not nil, writes the file into the log: after its content is on the disk, and before
// anybody is told that it is kept. still is asked in the transaction that enters it: the keeper may have changed meanwhile.
func (c *Core) store(run string, file intake.File, want string, content io.Reader, asks bool, note func(intake.File) error, still func(runRow) error) (out object, err error) {
	key, _, err := c.runKey(run)
	if err != nil {
		return out, err
	}
	id := chance()
	path := c.objectPath(id)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		c.failed(err)
		return out, err
	}
	target, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		c.failed(err)
		return out, err
	}
	w := &writing{core: c, run: run, file: target, asks: asks}
	kept, replaced := false, int64(0)
	defer func() {
		_ = target.Close()
		if !kept {
			_ = os.Remove(path)
		}
		c.came(run, w.stored, kept, replaced)
		c.failed(err)
	}()
	sealed, contentKey, err := crypt.NewWriter(w)
	if err != nil {
		return out, err
	}
	defer clear(contentKey)
	short, long := sha256.New(), sha512.New384()
	size, err := copyContent(io.MultiWriter(short, long, sealed), content)
	if err != nil {
		return out, err
	}
	if err := errors.Join(sealed.Close(), target.Sync()); err != nil {
		return out, err
	}
	if err := errors.Join(syncFolder(filepath.Dir(path)), syncFolder(c.path(dirObjects))); err != nil {
		return out, err
	}
	stored := costs(crypt.Size(size))
	if asks {
		if err := c.take(run, stored-w.stored); err != nil {
			return out, err
		}
		w.stored = stored
	}
	digest := hex.EncodeToString(short.Sum(nil))
	if want != "" && digest != want {
		return out, &intake.Fault{Code: intake.CodeMalformed, Message: "the content does not have the digest that it was sent with"}
	}
	file.Size, file.SHA384 = size, hex.EncodeToString(long.Sum(nil))
	about, err := aboutOf(file, digest)
	if err != nil {
		return out, err
	}
	column, long384 := "", ""
	if file.Kind == kindBody {
		column, long384 = digest, file.SHA384
	}
	out = object{id: id, stored: stored, File: file, sha256: digest, key: key.Wrap(contentKey, contentText(run, id))}
	if note != nil {
		// The room was taken above. What the list allows is asked before the log says that the file is kept, and
		// again when it is entered.
		if _, err := c.replaces(c.state.db, key, run, file); err != nil {
			return out, err
		}
		if err := note(file); err != nil {
			return out, err
		}
	}
	var old []object
	double := false
	err = c.state.change(func(tx *sql.Tx) error {
		old, double = nil, false
		var row runRow
		err := tx.QueryRow("SELECT keeper, spool, sender, going FROM runs WHERE id = ?", run).Scan(&row.keeper, &row.spool, &row.sender, &row.going)
		switch {
		case errors.Is(err, sql.ErrNoRows) || row.going:
			return errGone
		case err != nil:
			return err
		}
		if err := still(row); err != nil {
			return err
		}
		if column != "" {
			err := tx.QueryRow("SELECT 1 FROM objects WHERE run = ? AND sha256 = ?", run, column).Scan(new(int))
			if double = err == nil; double || !errors.Is(err, sql.ErrNoRows) {
				return err
			}
		} else {
			if old, err = c.replaces(tx, key, run, file); err != nil {
				return err
			}
			for _, o := range old {
				if _, err := tx.Exec("DELETE FROM objects WHERE id = ?", o.id); err != nil {
					return err
				}
			}
		}
		if _, err := tx.Exec("INSERT INTO objects (id, run, sha256, sha384, stored, key, about) VALUES (?, ?, ?, ?, ?, ?, ?)",
			id, run, column, long384, stored, out.key, key.Wrap(about, aboutText(run, id))); err != nil {
			return err
		}
		change := int64(0)
		if asks {
			change = stored
		}
		for _, o := range old {
			change -= o.stored
		}
		_, err = tx.Exec("UPDATE runs SET used = max(0, used + ?) WHERE id = ?", change, run)
		return err
	})
	if err != nil || double {
		return out, err
	}
	kept = true
	for _, o := range old {
		replaced += o.stored
		c.drop(o.id)
	}
	return out, nil
}

// replaces gives the files whose place a new one takes, when the limits of the list allow it.
func (c *Core) replaces(from querier, key crypt.Key, run string, file intake.File) (old []object, err error) {
	files, err := objects(from, key, run, "run = ? AND sha256 = ''", run)
	if err != nil {
		return nil, err
	}
	names := listed(file.Name)
	_, checkpoint := file.Checkpoint()
	over := checkpoint || file.Kind == intake.FileResult && file.Name == intake.ChangesName
	for _, o := range files {
		if _, is := o.Checkpoint(); o.Kind == file.Kind && o.Name == file.Name || is && over {
			old = append(old, o)
		} else {
			names += listed(o.Name)
		}
	}
	if names > c.nameLimit {
		return nil, &intake.Fault{Code: intake.CodeRefused, Message: "the names of the files of this run are too long together"}
	}
	if len(files)-len(old) >= mostFiles {
		return nil, &intake.Fault{Code: intake.CodeCut, Message: "the run has too many files"}
	}
	return old, nil
}

// copyContent tells an error of the sender from one of the disk.
func copyContent(to io.Writer, from io.Reader) (int64, error) {
	buffer := make([]byte, 64<<10)
	total := int64(0)
	for {
		n, err := from.Read(buffer)
		if n > 0 {
			if _, err := to.Write(buffer[:n]); err != nil {
				return total, err
			}
			total += int64(n)
		}
		if err == io.EOF {
			return total, nil
		}
		if err != nil {
			return total, errSender{err}
		}
	}
}

// drop removes the file of an object that is not in the list any more. When it stays, the next start takes it.
func (c *Core) drop(id string) {
	if err := os.Remove(c.objectPath(id)); err != nil && !errors.Is(err, os.ErrNotExist) {
		c.trouble("the file of an object was not removed", err)
	}
}

// sweep removes the files that no list names: what a stop left behind.
func (c *Core) sweep() error {
	copies, err := filepath.Glob(c.path(prefixCopy + "*"))
	if err != nil {
		return err
	}
	for _, folder := range copies {
		if err := os.RemoveAll(folder); err != nil {
			return err
		}
	}
	known := map[string]bool{}
	ids, err := c.state.texts("SELECT id FROM objects")
	if err != nil {
		return err
	}
	for _, id := range ids {
		known[id] = true
	}
	return filepath.WalkDir(c.path(dirObjects), func(path string, entry os.DirEntry, err error) error {
		if err != nil || entry.IsDir() || known[entry.Name()] {
			return err
		}
		return os.Remove(path)
	})
}

// keepPart keeps a part of a record. The Writer calls it inside its transaction.
func (c *Core) keepPart(run string, digest record.Digest, content []byte) (stored int64, err error) {
	if run == "" {
		return 0, errors.New("core: a part of a record has no run")
	}
	long, there, err := c.bodyDigest(run, digest.SHA256)
	if err != nil {
		return 0, err
	}
	if there {
		if long != digest.SHA384 {
			return 0, errDamaged
		}
		return 0, nil
	}
	made, err := c.store(run, intake.File{Kind: kindBody}, digest.SHA256, bytes.NewReader(content), false, nil,
		func(runRow) error { return nil })
	return made.stored, err
}

// keeperIs is the check that a keeper is still the one of its run.
func (c *Core) keeperIs(from intake.Keeper) func(runRow) error {
	return func(row runRow) error {
		if row.sender != c.sender {
			return errRestored
		}
		return speaks(row, from, "")
	}
}

// put is store for the callers from outside: it cuts the run off when the quota is reached.
func (c *Core) put(ctx context.Context, run string, file intake.File, want string, content io.Reader, note func(intake.File) error, still func(runRow) error) (intake.File, error) {
	made, err := c.store(run, file, want, content, true, note, still)
	var sender errSender
	_, checkpoint := file.Checkpoint()
	switch {
	case errors.Is(err, errQuota) && checkpoint:
		return made.File, &intake.Fault{Code: intake.CodeRefused, Message: "there is no room for a checkpoint of this size"}
	case errors.Is(err, errQuota) && file.Kind == intake.FileState:
		return made.File, &intake.Fault{Code: intake.CodeRefused, Message: "there is no room for a saved state of this size"}
	case errors.Is(err, errQuota) && file.Kind != intake.FileUpload:
		c.mu.Lock()
		defer c.mu.Unlock()
		if err := c.cutOff(context.WithoutCancel(ctx), run); err != nil {
			c.trouble("the record that a run was cut off was not written", err)
		}
		return made.File, errQuota
	case errors.As(err, &sender) && errors.As(sender.error, new(*intake.Fault)):
		return made.File, sender.error
	case errors.As(err, &sender):
		return made.File, &intake.Fault{Code: intake.CodeMalformed, Message: "the content ended too early"}
	}
	return made.File, err
}

// PutBody is part of [intake.Backend].
func (c *Core) PutBody(ctx context.Context, from intake.Keeper, short string, content io.Reader) error {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	if _, err := c.admitted(from, ""); err != nil {
		return c.told(from, err)
	}
	if !isSHA256(short) {
		return &intake.Fault{Code: intake.CodeMalformed, Message: "a body has its SHA-256 as its name"}
	}
	if _, there, err := c.bodyDigest(from.Run, short); err != nil {
		return c.told(from, err)
	} else if there {
		// The same content again takes no room, and is still read, so that a wrong one is not confirmed.
		sum := sha256.New()
		if _, err := io.Copy(sum, content); err != nil || hex.EncodeToString(sum.Sum(nil)) != short {
			return &intake.Fault{Code: intake.CodeMalformed, Message: "the content does not have the digest that it was sent with"}
		}
		return nil
	}
	_, err = c.put(ctx, from.Run, intake.File{Kind: kindBody}, short, content, nil, c.keeperIs(from))
	return c.told(from, err)
}

// noteFile writes that a file of a keeper came, with its digest. After a restore or a loss on the disk the log then
// says what should be there. The same file sent again is not written again.
func (c *Core) noteFile(ctx context.Context, from intake.Keeper, file intake.File) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if _, err := c.admitted(from, ""); err != nil {
		return err
	}
	if err := c.settle(ctx, from.Run); err != nil {
		return err
	}
	known, _, err := c.inLog(ctx, from.Run)
	if err != nil {
		return err
	}
	if !known.Started {
		return record.ErrNotStarted
	}
	files, err := c.list(from.Run)
	if err != nil {
		return err
	}
	if slices.Contains(files, file) {
		return nil
	}
	event := record.Event{Kind: "file", Origin: "host.vm", Trust: "host", Outcome: "ok", Ts: c.Now().UnixMicro(),
		Summary: "File kept: " + file.Kind, Actor: &record.Actor{Kind: "system", VouchedBy: "cluster"},
		Attrs: record.ObjectValue(record.Field("act", record.TextValue("move")), record.Field("bytes", record.WholeValue(file.Size)),
			record.Field("digest", record.TextValue("sha384:"+file.SHA384)), record.Field("direction", record.TextValue("out")),
			record.Field("files", record.WholeValue(1)), record.Field("path", record.TextValue(file.Name)), record.Field("via", record.TextValue(file.Kind)))}
	return c.note(ctx, from.Run, func(ctx context.Context, w *record.Writer) error {
		_, err := w.Observe(ctx, from.Run, event)
		return err
	})
}

// PutFile is part of [intake.Backend].
func (c *Core) PutFile(ctx context.Context, from intake.Keeper, kind, name string, content io.Reader) (intake.File, error) {
	leave, err := c.enter()
	if err != nil {
		return intake.File{}, err
	}
	defer leave()
	if _, err := c.admitted(from, ""); err != nil {
		return intake.File{}, c.told(from, err)
	}
	if kind != intake.FileResult && kind != intake.FileState {
		return intake.File{}, &intake.Fault{Code: intake.CodeMalformed, Message: "a keeper writes a result or a state"}
	}
	if err := intake.CheckName(name); err != nil {
		return intake.File{}, err
	}
	file := intake.File{Kind: kind, Name: name}
	if _, is := file.Checkpoint(); is {
		room, err := c.roomForCheckpoint(from.Run)
		if err != nil {
			return intake.File{}, c.told(from, err)
		}
		content = &atMost{from: content, left: room, what: "a checkpoint"}
	}
	if kind == intake.FileState {
		room, err := c.roomForState(from.Run)
		if err != nil {
			return intake.File{}, c.told(from, err)
		}
		content = &atMost{from: content, left: room, what: "a saved state"}
	}
	out, err := c.put(ctx, from.Run, file, "", content, func(file intake.File) error {
		return c.noteFile(context.WithoutCancel(ctx), from, file)
	}, c.keeperIs(from))
	return out, c.told(from, err)
}

// roomForCheckpoint is how long the next checkpoint may be. Half of the quota stays for the records and for the result.
func (c *Core) roomForCheckpoint(run string) (int64, error) {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	r, err := c.room(run)
	if err != nil {
		return 0, err
	}
	return min(intake.MaxCheckpoint, max(0, r.quota/2-r.used-r.coming)), nil
}

// stateReserve is what a saved state leaves of the quota for the last records of its run.
const stateReserve = 4 << 20

// roomForState is how long a saved state may be. One that is too long is refused and cuts nothing off.
func (c *Core) roomForState(run string) (int64, error) {
	c.space.mu.Lock()
	defer c.space.mu.Unlock()
	r, err := c.room(run)
	if err != nil {
		return 0, err
	}
	return max(0, r.quota-r.used-r.coming-stateReserve), nil
}

// atMost refuses a content that is longer than left.
type atMost struct {
	from io.Reader
	left int64
	what string
}

func (a *atMost) Read(p []byte) (int, error) {
	n, err := a.from.Read(p)
	if a.left -= int64(n); a.left < 0 {
		return 0, &intake.Fault{Code: intake.CodeRefused, Message: "there is no room for " + a.what + " of this size"}
	}
	return n, err
}

// OpenFile is part of [intake.Backend].
func (c *Core) OpenFile(ctx context.Context, from intake.Keeper, kind, name string) (intake.File, io.ReadCloser, error) {
	leave, err := c.enter()
	if err != nil {
		return intake.File{}, nil, err
	}
	_, err = c.admitted(from, "")
	leave()
	if err != nil {
		return intake.File{}, nil, c.told(from, err)
	}
	if kind != intake.FileUpload && kind != intake.FileState {
		return intake.File{}, nil, &intake.Fault{Code: intake.CodeMalformed, Message: "a keeper reads an upload or a state"}
	}
	if kind == intake.FileState {
		file, content, err := c.openState(ctx, from.Run)
		return file, content, c.told(from, err)
	}
	return c.Open(ctx, from.Run, kind, name)
}

var errNoState = &intake.Fault{Code: intake.CodeNotFound, Message: "there is no saved state that this run can go on from"}

// openState opens the saved state of the run that this one goes on from. Only the one who created both gets it, and only after
// the end of the first. Everybody else hears the same as of a run that is not there.
func (c *Core) openState(ctx context.Context, run string) (none intake.File, _ io.ReadCloser, err error) {
	now, there, err := c.Look(ctx, run)
	if err != nil {
		return none, nil, err
	}
	if !there || now.Creator == "" || now.Resumes == "" || now.Resumes == run {
		return none, nil, errNoState
	}
	before, there, err := c.Look(ctx, now.Resumes)
	if err != nil {
		return none, nil, err
	}
	if !there || before.Removed != nil || before.Creator != now.Creator || before.Row.State == "" {
		return none, nil, errNoState
	}
	file, content, err := c.Open(ctx, now.Resumes, intake.FileState, intake.StateName)
	if intake.IsCode(err, intake.CodeNotFound) {
		err = errNoState
	}
	return file, content, err
}

// Files is part of [intake.Backend].
func (c *Core) Files(ctx context.Context, from intake.Keeper) ([]intake.File, error) {
	leave, err := c.enter()
	if err != nil {
		return nil, err
	}
	_, err = c.admitted(from, "")
	leave()
	if err != nil {
		return nil, c.told(from, err)
	}
	return c.List(ctx, from.Run)
}

// The rest is for the program around the core. It has checked who asks: the core knows no rights.

// Put keeps a file of a run in the place of the one with its name. An upload can come before the first keeper
// does. An upload that has no room is refused and cuts nothing off, since no program makes it.
func (c *Core) Put(ctx context.Context, run, kind, name string, content io.Reader) (intake.File, error) {
	leave, err := c.enter()
	if err != nil {
		return intake.File{}, err
	}
	defer leave()
	if kind != intake.FileUpload && kind != intake.FileState && kind != intake.FileResult {
		return intake.File{}, errors.New("core: no such kind of a file")
	}
	if err := intake.CheckName(name); err != nil {
		return intake.File{}, err
	}
	origin, err := c.origin(ctx, run)
	if err != nil {
		return intake.File{}, err
	}
	c.mu.Lock()
	_, err = c.ensure(context.WithoutCancel(ctx), run, origin)
	c.mu.Unlock()
	if err != nil {
		return intake.File{}, err
	}
	return c.put(ctx, run, intake.File{Kind: kind, Name: name}, "", content, nil, func(runRow) error { return nil })
}

// List gives the files of a run that have a name.
func (c *Core) List(_ context.Context, run string) ([]intake.File, error) {
	leave, err := c.enter()
	if err != nil {
		return nil, err
	}
	defer leave()
	return c.list(run)
}

// list is [Core.List] for whoever has entered. Entering twice would wait for ever for a [Core.Close] in between.
func (c *Core) list(run string) ([]intake.File, error) {
	key, _, err := c.runKey(run)
	if err != nil {
		return nil, err
	}
	found, err := objects(c.state.db, key, run, "run = ? AND sha256 = '' ORDER BY rowid", run)
	files := make([]intake.File, 0, len(found))
	for _, o := range found {
		files = append(files, o.File)
	}
	return files, err
}

// Open reads a file of a run. The content is whole only when the reader came to io.EOF; one that was changed on
// the disk ends in an error before the first wrong byte.
func (c *Core) Open(_ context.Context, run, kind, name string) (intake.File, io.ReadCloser, error) {
	return c.open(run, "run = ? AND sha256 = ''", []any{run}, func(o object) bool { return o.Kind == kind && o.Name == name })
}

// OpenBody reads the body of an event by its SHA-256 in hex.
func (c *Core) OpenBody(_ context.Context, run, short string) (io.ReadCloser, error) {
	if !isSHA256(short) {
		return nil, errNoFile
	}
	_, content, err := c.open(run, "run = ? AND sha256 = ?", []any{run, short}, func(object) bool { return true })
	return content, err
}

// OpenBlob reads a body by the SHA-384 in hex that a record names. One that only another run has is not found.
func (c *Core) OpenBlob(_ context.Context, run, digest string) (intake.File, io.ReadCloser, error) {
	return c.open(run, "run = ? AND sha256 != '' AND sha384 = ?", []any{run, digest}, func(o object) bool { return o.SHA384 == digest })
}

var errNoFile = &intake.Fault{Code: intake.CodeNotFound, Message: "there is no such file"}

func (c *Core) open(run, where string, values []any, is func(object) bool) (intake.File, io.ReadCloser, error) {
	leave, err := c.enter()
	if err != nil {
		return intake.File{}, nil, err
	}
	defer leave()
	// From before the look on: what is found is not taken away until it is closed.
	c.readers.add(run, 1)
	letGo := sync.OnceFunc(func() { c.readers.add(run, -1) })
	given := false
	defer func() {
		if !given {
			letGo()
		}
	}()
	key, _, err := c.runKey(run)
	if err != nil {
		return intake.File{}, nil, err
	}
	found, err := objects(c.state.db, key, run, where, values...)
	if err != nil {
		return intake.File{}, nil, err
	}
	for _, o := range found {
		if !is(o) {
			continue
		}
		contentKey, err := key.Unwrap(o.key, contentText(run, o.id))
		if err != nil {
			return intake.File{}, nil, errDamaged
		}
		defer clear(contentKey)
		file, err := os.Open(c.objectPath(o.id))
		if errors.Is(err, os.ErrNotExist) {
			return intake.File{}, nil, errDamaged
		} else if err != nil {
			return intake.File{}, nil, err
		}
		content, err := crypt.NewReader(file, contentKey)
		if err != nil {
			return intake.File{}, nil, errors.Join(err, file.Close())
		}
		given = true
		out := &opened{content: content, file: file, letGo: letGo}
		out.limit = time.AfterFunc(cmp.Or(c.readers.most, mostReading), func() {
			out.over.Store(true)
			letGo()
		})
		return o.File, out, nil
	}
	return intake.File{}, nil, errNoFile
}

// opened is a file that somebody reads.
type opened struct {
	content io.Reader
	file    *os.File
	letGo   func()
	limit   *time.Timer
	over    atomic.Bool
}

func (o *opened) Read(into []byte) (int, error) {
	if o.over.Load() {
		return 0, errSlow
	}
	return o.content.Read(into)
}

func (o *opened) Close() error {
	o.limit.Stop()
	defer o.letGo()
	return o.file.Close()
}

// Remove takes a file of a run away. Its key goes with it.
func (c *Core) Remove(_ context.Context, run, kind, name string) error {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	files, _, err := c.takeAway(run, func(o object) bool { return o.Kind == kind && o.Name == name }, "")
	if err == nil && files == 0 {
		return errNoFile
	}
	return err
}

// takeAway removes the named files of a run that fit. also is one more statement for the row of the run, in the same
// transaction.
func (c *Core) takeAway(run string, is func(object) bool, also string) (files, bytes int64, err error) {
	key, _, err := c.runKey(run)
	if err != nil {
		return 0, 0, err
	}
	var gone []object
	err = c.state.change(func(tx *sql.Tx) error {
		found, err := objects(tx, key, run, "run = ? AND sha256 = ''", run)
		if err != nil {
			return err
		}
		gone = nil
		for _, o := range found {
			if is(o) {
				gone = append(gone, o)
				if _, err := tx.Exec("DELETE FROM objects WHERE id = ?", o.id); err != nil {
					return err
				}
				if _, err := tx.Exec("UPDATE runs SET used = max(0, used - ?) WHERE id = ?", o.stored, run); err != nil {
					return err
				}
			}
		}
		if also != "" {
			_, err = tx.Exec("UPDATE runs SET "+also+" WHERE id = ?", run)
		}
		return err
	})
	if err != nil {
		return 0, 0, err
	}
	for _, o := range gone {
		c.drop(o.id)
		c.came(run, 0, true, o.stored)
		bytes += o.Size
	}
	return int64(len(gone)), bytes, nil
}
