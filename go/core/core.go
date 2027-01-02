package core

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/core/crypt"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/recordsqlite"
)

var (
	// ErrInUse: another core works on this volume.
	ErrInUse = errors.New("core: another program has the volume")
	// ErrTakenOver: another core has written the mark, for example one that was started from a backup. This one
	// has stopped, and must not go on.
	ErrTakenOver = errors.New("core: another core has taken over")
	// ErrHalfRestored: a restore into this folder did not come to its end.
	ErrHalfRestored = errors.New("core: a restore into this folder did not end; begin it again in an empty folder")
	errClosed       = errors.New("core: closed")
)

// Options are what a core gets from outside.
type Options struct {
	// Dir is the volume. It is a disk of the machine, and only the core uses it.
	Dir string
	// Keys and StoreKey have the secrets. They must not be on the volume.
	Keys     SealKeys
	StoreKey StoreKey
	// NewSealKeys is the fingerprint of the seal keys when they are not the ones that the volume was last opened with.
	NewSealKeys string
	// Marks keeps the mark, outside the volume.
	Marks Marks
	// Quota is how many bytes a run may store until somebody raises it for the run: bodies, files and records.
	// 0: 10 GiB.
	Quota int64
	// ResultDays is how long the results and saved states of a run stay after its end. 0: 30 days.
	ResultDays int
	// Reserve is the disk space that is kept back for the ends of the runs when the disk is full. 0: 64 MiB.
	Reserve int64
	// Origin says who created a run, when the core first hears of it. With an error the run is not made: a
	// [intake.Fault] is the answer to the keeper. Nil: every run is made, and nobody is known as its creator.
	Origin func(ctx context.Context, run string) (Origin, error)
	// Now is the clock. Nil: the one of the machine.
	Now func() time.Time
	// Log is for the person who runs the core. No secret and no content goes there. Nil: nothing is said.
	Log *slog.Logger

	// free gives the free bytes of the disk; after is called when a step is in the log and before anybody knows
	// it. Both are for tests.
	free  func() (int64, error)
	after func()
}

const (
	defaultQuota = 10 << 30
	// The days for which results stay, when nobody says it, and at most.
	defaultResultDays = 30
	mostResultDays    = 3650
	defaultReserve    = 64 << 20
)

// Core is a core at work. It is the [intake.Backend] of its keepers.
type Core struct {
	Options
	// between is nil but in a test: it runs when the keepers of a run are shut out and its end is not written yet.
	between   func() error
	sender    string
	signers   []record.Signer
	wrap      crypt.Key
	markKey   []byte
	startsKey []byte
	held      *os.File
	state     *state
	log       *recordsqlite.Store
	marker    *marker

	// writer signs. bare writes the same log without keys, when the log must go on and must not be sealed.
	writer, bare *record.Writer
	// both do the same for several items in one transaction.
	joint, jointBare *joint
	bareWhy          atomic.Value

	// mu is held by whoever writes to a run: the check of the keeper, the step and the record belong together.
	mu    sync.Mutex
	space space
	turns turns
	beats beats
	// exports are the files that somebody reads now.
	exports exports
	// nameLimit is mostNames, and less in a test.
	nameLimit int
	purge     purge
	news      news
	reading   reading
	readers   readers
	uploads   uploads
	counting  counting

	// using is held for reading by every call, and for writing by Close: nobody finds a closed file.
	using    sync.RWMutex
	stopOnce sync.Once
	stopped  chan struct{}
	stopWhy  error
	cancel   context.CancelFunc
	working  sync.WaitGroup
}

var _ intake.Backend = (*Core)(nil)

func (o *Options) complete() error {
	if o.Dir == "" || o.Marks == nil {
		return errors.New("core: a core needs its volume and a place for its mark")
	}
	if o.Quota == 0 {
		o.Quota = defaultQuota
	}
	if o.ResultDays == 0 {
		o.ResultDays = defaultResultDays
	}
	if o.ResultDays < 0 || o.ResultDays > mostResultDays {
		return errors.New("core: results are kept for 1 day to 3650")
	}
	if o.Reserve == 0 {
		o.Reserve = defaultReserve
	}
	if o.Quota < 0 || o.Reserve < 0 {
		return errors.New("core: the quota and the reserve are not below 0")
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	if o.Log == nil {
		o.Log = slog.New(slog.DiscardHandler)
	}
	if o.free == nil {
		dir := o.Dir
		o.free = func() (int64, error) { return freeOn(dir) }
	}
	return nil
}

const (
	fileState    = "core.db"
	fileLog      = "log.db"
	fileReserve  = "reserve"
	fileLock     = "lock"
	fileHalf     = "restoring"
	dirSenders   = "senders"
	dirObjects   = "objects"
	keyCheckText = "aviary-store/v1 check"
	sealKeysText = "aviary-store/v1 seal-keys"
	// prefixCopy begins the name of a folder that a backup or an export uses for a moment.
	prefixCopy = "copy-"
)

func (c *Core) path(names ...string) string {
	return filepath.Join(append([]string{c.Dir}, names...)...)
}

// chance gives a text of 32 hex digits.
func chance() string {
	var raw [16]byte
	_, _ = rand.Read(raw[:])
	return hex.EncodeToString(raw[:])
}

// Open starts a core on its volume. A volume that is new gets a new sender. One that is not in the state that the
// mark outside names was put back or rewritten, and gets a new sender that names the old one; the runs that were
// live belong to the old one and cannot go on.
func Open(ctx context.Context, options Options) (c *Core, err error) {
	if err := options.complete(); err != nil {
		return nil, err
	}
	c = &Core{Options: options, stopped: make(chan struct{}), cancel: func() {}}
	c.exports.making = make(chan struct{}, mostMade)
	c.nameLimit = mostNames
	c.reading.pages = make(chan struct{}, mostPages)
	c.purge.wake = make(chan struct{}, 1)
	c.space.runs = map[string]*room{}
	defer func() {
		if err != nil {
			err = errors.Join(err, c.release())
			c = nil
		}
	}()
	if c.signers, err = signersOf(options.Keys); err != nil {
		return c, err
	}
	store, err := storeKeysOf(options.StoreKey)
	if err != nil {
		return c, err
	}
	c.wrap, c.markKey, c.startsKey = store.wrap, store.mark, store.starts
	if err = makeFolder(c.Dir); err != nil {
		return c, err
	}
	if c.held, err = lock(c.path(fileLock)); err != nil {
		return c, err
	}
	if _, half := os.Lstat(c.path(fileHalf)); !errors.Is(half, os.ErrNotExist) {
		return c, ErrHalfRestored
	}
	for _, dir := range []string{dirSenders, dirObjects} {
		if err = makeFolder(c.path(dir)); err != nil {
			return c, err
		}
	}
	if c.state, err = openState(c.path(fileState)); err != nil {
		return c, err
	}
	if err = c.begin(ctx); err != nil {
		return c, err
	}
	if err = c.finishDeletions(ctx); err != nil {
		return c, err
	}
	if err = c.sweep(); err != nil {
		return c, err
	}
	if err = c.makeReserve(); err != nil && !isFull(err) {
		return c, err
	}
	running, cancel := context.WithCancel(context.Background())
	c.cancel = cancel
	c.working.Go(func() { c.marker.loop(running, c.stop, c.trouble) })
	c.working.Go(func() { c.purgeLoop(running) })
	// A stop may have come between a deletion and this.
	c.purgeSoon()
	return c, nil
}

func (c *Core) trouble(what string, err error) { c.Log.Error(what, "error", err) }

// begin finds out who this core is, and says outside that it has started.
func (c *Core) begin(ctx context.Context) error {
	own, there, err := c.state.own()
	if err != nil {
		return err
	}
	outside, err := c.Marks.Load(ctx)
	if err != nil {
		return fmt.Errorf("core: the mark outside the volume cannot be read: %w", err)
	}
	if there {
		if _, err := c.wrap.Unwrap(own.keyCheck, keyCheckText); err != nil {
			return errors.New("core: the key of the store is not the one that this volume was made with")
		}
		if err := c.sameSealKeys(own); err != nil {
			return err
		}
	}
	var mark *Mark
	if outside != nil {
		if mark, err = markOf(outside, c.markKey); err != nil {
			return err
		}
	}
	why := ""
	switch {
	case !there && mark == nil:
		if own, err = c.newSender(ctx, "", nil); err != nil {
			return err
		}
	case !there:
		why = "the volume is empty and the mark is not"
	case own.restored:
		why = "the volume was made from a backup"
	default:
		if why, err = c.older(own, mark); err != nil {
			return err
		}
	}
	if why != "" {
		previous := own.sender
		if why == whyMore {
			// Nobody sealed that log, so the new one goes on from the sender that the mark names.
			if previous = ""; mark != nil && isSender(mark.Sender) {
				if _, err := os.Stat(c.path(dirSenders, mark.Sender, fileLog)); err == nil {
					previous = mark.Sender
				}
			}
		}
		if own, err = c.newSender(ctx, previous, mark); err != nil {
			return err
		}
		c.Log.Warn("the core is a new sender", "why", why, "sender", own.sender)
	}
	return c.work(ctx, own, outside, mark)
}

// older says why the volume is not in the state that the mark names, or "".
func (c *Core) older(own ownRow, mark *Mark) (string, error) {
	switch {
	case mark == nil && own.boot == "":
		// The first start did not come to its end. Its log has nothing.
		return c.onlyBegun(own.sender, nil)
	case mark == nil:
		return "the mark is gone", nil
	case mark.Boot != own.boot && (own.nextBoot == "" || mark.Boot != own.nextBoot):
		return "the volume is not from the last start of the core", nil
	case mark.Sender != own.sender:
		// The start as a new sender did not come to its end: the mark is still the one of the old. It says nothing
		// about this log, so this log must have nothing but what that start wrote.
		return c.onlyBegun(own.sender, mark)
	}
	store, err := recordsqlite.Open(c.path(dirSenders, own.sender, fileLog))
	if err != nil {
		return "", err
	}
	why := ""
	err = store.View(context.Background(), func(r record.Reader) error {
		heads := map[string]Head{}
		for run, head := range mark.Runs {
			heads[run] = head
		}
		if mark.Install.Seq > 0 {
			heads[""] = mark.Install
		}
		for run, head := range heads {
			ok, err := holds(r, run, head)
			if err == nil && !ok && run != "" {
				// The mark of a run that was deleted since may still stand there.
				for _, err := range r.Entries(record.EntryQuery{Kind: "tombstone", Run: run}) {
					if ok = err == nil; err != nil {
						return err
					}
				}
			}
			if err != nil {
				return err
			}
			if !ok {
				why = "the log does not have the newest heads that were sealed"
			}
		}
		return nil
	})
	return why, errors.Join(err, store.Close())
}

const whyMore = "the log of a sender that no mark names has more than its beginning"

// onlyBegun says why the log of a sender is more than what [Core.newSender] writes, or "". Such a log was never
// sealed. With anything else in it, somebody without the keys could have written it, and the core would seal it.
func (c *Core) onlyBegun(sender string, mark *Mark) (string, error) {
	store, err := recordsqlite.Open(c.path(dirSenders, sender, fileLog))
	if err != nil {
		return "", err
	}
	fits := true
	err = store.View(context.Background(), func(r record.Reader) error {
		for _, err := range r.Runs() {
			fits = false
			return err
		}
		entries := 0
		for entry, err := range r.Entries(record.EntryQuery{}) {
			if err != nil {
				return err
			}
			if entries++; entries > 1 || mark == nil || entry.Kind != "restore-accepted" {
				fits = false
				return nil
			}
			body, err := record.Parse(entry.Body, record.MaxLine)
			if err != nil {
				return err
			}
			previous, _ := body.Get("previousSender").Text()
			head, _ := body.Get("markHead").Text()
			seq, _ := body.Get("markSeq").Whole()
			if previous != mark.Sender || head != mark.Install.Hash.String() || seq != mark.Install.Seq {
				fits = false
			}
		}
		if mark != nil && entries == 0 {
			fits = false
		}
		return nil
	})
	if err = errors.Join(err, store.Close()); err != nil || fits {
		return "", err
	}
	return whyMore, nil
}

// newSender makes a log with a sender of its own. After a restore its first entry names the old sender and the
// newest head that is known of it, so that whoever reads the new log knows that there is an older one.
// sameSealKeys holds the seal keys against the ones that this volume was last opened with. Another pair is a new pin for
// every client, so somebody has to say that it is meant.
func (c *Core) sameSealKeys(own ownRow) error {
	was, err := c.wrap.Unwrap(own.sealKeys, sealKeysText)
	if err != nil {
		return fmt.Errorf("core: the fingerprint of the seal keys in the database: %w", err)
	}
	now := c.Identity().Fingerprint()
	switch {
	case string(was) == now:
		return nil
	case c.NewSealKeys != now:
		return fmt.Errorf("core: the seal keys have the fingerprint %s, and this volume was made with %s; when that is meant, name the new one", now, was)
	}
	c.Log.Warn("the core has new seal keys", "before", string(was), "now", now)
	return c.state.exec("UPDATE core SET seal_keys = ?", c.wrap.Wrap([]byte(now), sealKeysText))
}

func (c *Core) newSender(ctx context.Context, previous string, mark *Mark) (ownRow, error) {
	own := ownRow{sender: newDeviceID(), keyCheck: c.wrap.Wrap([]byte(keyCheckText), keyCheckText),
		sealKeys: c.wrap.Wrap([]byte(c.Identity().Fingerprint()), sealKeysText)}
	if mark != nil {
		own.boot = mark.Boot
	}
	var link []record.Member
	if previous != "" || mark != nil {
		newest := Head{}
		if previous != "" {
			var err error
			if newest, err = c.newestEntry(ctx, previous); err != nil {
				return own, err
			}
		}
		link = []record.Member{record.Field("newHead", record.TextValue(newest.Hash.String())), record.Field("newSeq", record.WholeValue(newest.Seq))}
		if mark != nil {
			link = append(link, record.Field("markHead", record.TextValue(mark.Install.Hash.String())),
				record.Field("markSeq", record.WholeValue(mark.Install.Seq)))
			if previous == "" {
				previous = mark.Sender
			}
		}
		link = append(link, record.Field("previousSender", record.TextValue(previous)))
	}
	if err := makeFolder(c.path(dirSenders, own.sender)); err != nil {
		return own, err
	}
	store, err := recordsqlite.Open(c.path(dirSenders, own.sender, fileLog))
	if err != nil {
		return own, err
	}
	err = store.Update(ctx, func(tx record.Tx) error {
		if err := tx.SetSender(own.sender); err != nil || link == nil {
			return err
		}
		entry, err := record.MakeInstallEntry(1, c.Now().UnixMicro(), "restore-accepted", nil, record.Hash{}, link...)
		if err != nil {
			return err
		}
		return tx.AddEntry(entry)
	})
	if err = errors.Join(err, store.Close()); err != nil {
		return own, err
	}
	return own, c.state.change(func(tx *sql.Tx) error {
		if _, err := tx.Exec("INSERT INTO senders (id, previous) VALUES (?, ?)", own.sender, previous); err != nil {
			return err
		}
		lost := int64(0)
		if link != nil {
			lost = c.Now().UnixMicro()
		}
		_, err := tx.Exec("INSERT OR REPLACE INTO core (one, sender, boot, next_boot, restored, key_check, seal_keys, lost) VALUES (1, ?, ?, '', 0, ?, ?, ?)",
			own.sender, own.boot, own.keyCheck, own.sealKeys, lost)
		return err
	})
}

// newDeviceID gives a UUID by chance in lower case.
func newDeviceID() string {
	raw := []byte(chance())
	raw[12] = '4'
	raw[16] = "89ab"[raw[16]&3]
	return string(slices.Concat(raw[:8], []byte("-"), raw[8:12], []byte("-"), raw[12:16], []byte("-"), raw[16:20], []byte("-"), raw[20:]))
}

func (c *Core) newestEntry(ctx context.Context, sender string) (Head, error) {
	store, err := recordsqlite.Open(c.path(dirSenders, sender, fileLog))
	if err != nil {
		return Head{}, err
	}
	var newest Head
	err = store.View(ctx, func(r record.Reader) error {
		entry, there, err := r.LastEntry()
		if err == nil && there {
			newest = Head{Seq: entry.ID, Hash: record.HashOf(entry.Body)}
		}
		return err
	})
	return newest, errors.Join(err, store.Close())
}

// work opens the log of the sender and moves the mark to this start. Only then a keeper is heard.
func (c *Core) work(ctx context.Context, own ownRow, outside []byte, mark *Mark) error {
	c.sender = own.sender
	next := Mark{Sender: own.sender, Boot: chance(), Runs: map[string]Head{}}
	if mark != nil && mark.Sender == own.sender {
		next.Install, next.Runs = mark.Install, mark.Runs
	}
	c.marker = &marker{marks: c.Marks, key: c.markKey, mark: next, stored: outside, changed: make(chan struct{}, 1)}
	var err error
	if c.log, err = recordsqlite.Open(c.path(dirSenders, own.sender, fileLog)); err != nil {
		return err
	}
	c.bareWhy.Store("no reason is known")
	if err := c.openWriters(ctx, c.log); err != nil {
		return err
	}
	// Three steps, so that a stop between any two of them does not look like a restore. The first one also takes the
	// start that the mark names now: it may be the one that failed before this, whose answer got lost.
	now := ""
	if mark != nil {
		now = mark.Boot
	}
	if err := c.state.exec("UPDATE core SET boot = ?, next_boot = ?", now, next.Boot); err != nil {
		return err
	}
	if err := c.marker.write(ctx); err != nil {
		if errors.Is(err, ErrMarkMoved) {
			return ErrTakenOver
		}
		return fmt.Errorf("core: the mark outside the volume was not written: %w", err)
	}
	if err := c.state.exec("UPDATE core SET boot = next_boot, next_boot = ''"); err != nil {
		return err
	}
	if mark == nil || mark.Sender != own.sender {
		// A new log is sealed at once: its first entry may say that there is an older one.
		return c.sealInstall(ctx)
	}
	return nil
}

func (c *Core) openWriters(ctx context.Context, log record.Store) error {
	open := func(keys func() ([]record.Signer, error)) (*record.Writer, *logStore, error) {
		store := &logStore{Store: log, core: c}
		w, err := record.NewWriter(ctx, record.WriterOptions{Store: store, Blobs: store, Keys: keys, DeviceID: c.sender,
			Clock:    func() int64 { return c.Now().UnixMicro() },
			Unsealed: func(run, why string) { c.Log.Error("a seal was not made", "run", run, "why", why) }})
		return w, store, err
	}
	both := func(keys func() ([]record.Signer, error)) (*record.Writer, *joint, error) {
		one, _, err := open(keys)
		if err != nil {
			return nil, nil, err
		}
		// A Writer of its own: an export holds the other one while it waits for the log.
		many, store, err := open(keys)
		return one, &joint{writer: many, store: store}, err
	}
	var err error
	if c.writer, c.joint, err = both(func() ([]record.Signer, error) { return c.signers, nil }); err != nil {
		return err
	}
	c.bare, c.jointBare, err = both(func() ([]record.Signer, error) { return nil, errors.New(c.bareWhy.Load().(string)) })
	return err
}

func (c *Core) sealInstall(ctx context.Context) error {
	if _, there, err := c.lastEntry(ctx); err != nil || !there {
		return err
	}
	return c.writer.SealWaiting(ctx)
}

func (c *Core) lastEntry(ctx context.Context) (entry record.InstallEntry, there bool, err error) {
	err = c.log.View(ctx, func(r record.Reader) (err error) {
		entry, there, err = r.LastEntry()
		return err
	})
	return entry, there, err
}

// signed runs f with the writer that signs. When the log does not have what was sealed before, it runs f again
// with the one that has no keys: the log goes on, is not sealed, and says why.
func (c *Core) signed(f func(*record.Writer) error) error {
	err := f(c.writer)
	var refused *sealRefused
	if !errors.As(err, &refused) {
		return err
	}
	c.bareWhy.Store(refused.why)
	return f(c.bare)
}

// joint is a Writer whose next calls all go into one transaction. Whoever uses it has c.mu.
type joint struct {
	writer *record.Writer
	store  *logStore
}

func (j *joint) run(ctx context.Context, acts []act) error {
	return j.store.Update(ctx, func(tx record.Tx) error {
		j.store.open = tx.(*logTx)
		defer func() { j.store.open = nil }()
		for _, f := range acts {
			if err := f(ctx, j.writer); err != nil {
				return err
			}
		}
		return nil
	})
}

// act is one call of a Writer.
type act func(context.Context, *record.Writer) error

// together is [Core.signed] for several acts that are all kept or none. The run has not ended: what a Writer
// remembers about an ended run would be ahead of a transaction that fails.
func (c *Core) together(ctx context.Context, acts []act) error {
	err := c.joint.run(ctx, acts)
	var refused *sealRefused
	if !errors.As(err, &refused) {
		return err
	}
	c.bareWhy.Store(refused.why)
	return c.jointBare.run(ctx, acts)
}

// stop ends the work at once. Nothing is confirmed any more.
func (c *Core) stop(why error) {
	c.stopOnce.Do(func() {
		c.stopWhy = why
		close(c.stopped)
		if why != nil && !errors.Is(why, errClosed) {
			c.trouble("the core has stopped", why)
		}
	})
}

// enter begins a call from outside. Its answer ends it. A call inside another one does not enter again.
func (c *Core) enter() (leave func(), err error) {
	c.using.RLock()
	if err := c.alive(); err != nil {
		c.using.RUnlock()
		return nil, err
	}
	return c.using.RUnlock, nil
}

func (c *Core) alive() error {
	select {
	case <-c.stopped:
		return c.stopWhy
	default:
		return nil
	}
}

// Stopped is closed when the core cannot go on. The program then ends. [Core.Close] gives the reason.
func (c *Core) Stopped() <-chan struct{} { return c.stopped }

// Close ends the work: what is on its way is brought to its end, the mark is written, and the volume is free.
func (c *Core) Close() error {
	c.stop(errClosed)
	c.exports.closeAll()
	c.using.Lock()
	defer c.using.Unlock()
	// One that was being written until now is ready only here.
	c.exports.closeAll()
	c.cancel()
	c.working.Wait()
	var err error
	if !errors.Is(c.stopWhy, errClosed) {
		err = c.stopWhy
	} else if c.held != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		// Without it the mark is older than the log, and that is allowed.
		if failed := c.marker.write(ctx); failed != nil {
			c.trouble("the last mark was not written", failed)
		}
	}
	return errors.Join(err, c.release())
}

func (c *Core) release() error {
	c.cancel()
	var err error
	if c.log != nil {
		err = c.log.Close()
	}
	if c.state != nil {
		err = errors.Join(err, c.state.db.Close())
	}
	if c.held != nil {
		err = errors.Join(err, c.held.Close())
	}
	c.log, c.state, c.held = nil, nil, nil
	return err
}

// Identity is what the core shows of itself. Its fingerprint goes into the status of the ClusterPolicy.
func (c *Core) Identity() runkey.Identity { return identityOf(c.sender, c.signers) }

func identityOf(sender string, signers []record.Signer) runkey.Identity {
	return runkey.Identity{Sender: sender, Keys: []record.PublicKey{signers[0].Public(), signers[1].Public()}}
}

// PublicOf gives what a client needs of seal keys: their public halves, without the sender, which a restore changes.
func PublicOf(keys SealKeys) (runkey.Identity, error) {
	signers, err := signersOf(keys)
	if err != nil {
		return runkey.Identity{}, err
	}
	return identityOf("", signers), nil
}

// FingerprintOf gives the fingerprint of seal keys, which clients pin and [Options.NewSealKeys] names.
func FingerprintOf(keys SealKeys) (string, error) {
	public, err := PublicOf(keys)
	if err != nil {
		return "", err
	}
	return public.Fingerprint(), nil
}

// Status is what a person who runs the core wants to know.
type Status struct {
	Sender string
	// Full: the disk has no room, and every run is cut off.
	Full bool
	// Mark is why the mark outside is behind the log, or nil.
	Mark error
}

// Status gives the state of now.
func (c *Core) Status() Status {
	c.marker.mu.Lock()
	defer c.marker.mu.Unlock()
	return Status{Sender: c.sender, Full: c.isFull(), Mark: c.marker.trouble}
}
