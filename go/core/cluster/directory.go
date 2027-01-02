package cluster

import (
	"cmp"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

const (
	// fresh is how old a picture may be when a question is answered with it. So a key that was taken away enters
	// for so long at most.
	fresh = 10 * time.Second
	// stale is how long the last picture still holds when the place gives no answer. Then nobody is let in.
	stale = time.Minute
	// again is the time between two looks for a key that is not in the picture. A new keeper does not wait, and
	// a stranger cannot make the core ask all the time.
	again = time.Second
	// grace is how long a read may take before the questions go on without it, and longest its end.
	grace   = 2 * time.Second
	longest = 30 * time.Second
)

// errUnsure is for a key that may belong to a run whose ConfigMap is damaged, or that two runs name.
var errUnsure = fmt.Errorf("%w: what it says about a run cannot be read", ErrUnknown)

// ErrUnknown: nobody can tell now who has which right.
var ErrUnknown = errors.New("cluster: the place outside cannot be read now")

// Directory answers from the place outside who a key is. The answer to each request comes from a picture that is a
// few seconds old at most, or a minute when the place gives no answer.
type Directory struct {
	source Source
	now    func() time.Time
	log    *slog.Logger

	mu sync.Mutex
	// last is the newest picture and good the moment before it was read. tried is the end of the newest read.
	last        *picture
	good, tried time.Time
	failed      bool
	told        string
	// running is the one read that is on its way, or nil.
	running *reading
}

// reading is one look at the place. Nobody who asks a question owns it, so none that leaves ends it.
type reading struct {
	// late is closed when the read has taken longer than grace, and done at its end.
	late, done chan struct{}
	err        error
}

// NewDirectory reads nothing yet. now is nil for the clock of the machine.
func NewDirectory(source Source, now func() time.Time, log *slog.Logger) *Directory {
	if now == nil {
		now = time.Now
	}
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return &Directory{source: source, now: now, log: log}
}

// Run is a run whose object is there.
type Run struct {
	ID, Creator string
	// Request is the digest of the request that created the run, or empty.
	Request string
	Created time.Time
	// StartBefore and StartOnce are the words of the request about its start, or empty.
	StartBefore time.Time
	StartOnce   string
	// Resumes is the run whose saved state it goes on from, or empty.
	Resumes string
	// Shown is the run in the form of the run API, as the operator describes it. Empty: it does not.
	Shown []byte
	// KeeperWholeEnd says that the end in Shown is the word of the run's keeper, and that the keeper said its log is whole.
	// False when nobody says so.
	KeeperWholeEnd bool
	// Upload is the archive that the request declares. Nil: none.
	Upload *Upload
	// KeeperKey and KeeperAddress lead to the keeper that the run has now. Both are empty when it has none, or when nobody can
	// say whose the key is.
	KeeperKey, KeeperAddress string
	keeper                   int64
	pin                      string
}

// Upload is an archive that a client sends into a run.
type Upload struct {
	Bytes int64
	// SHA384 is in hex.
	SHA384 string
}

// Access is what a key may do with one run.
type Access struct {
	Run string
	// Name is the name of the object that gives it, and By who made it.
	Name, By string
	// Use is to see the run, Delete to remove its records. They are apart: one does not bring the other.
	Use, Delete bool
	// Ended: the access was made for a run whose object is gone. Then the maker also has to be its creator, or a
	// Reader of all runs. Only the core knows the creator.
	Ended, Reader bool
	made, Expires time.Time
}

// Actor gives who acts with this access, for a record.
func (a Access) Actor() record.Actor {
	kind := "person"
	if strings.HasPrefix(a.By, "system:serviceaccount:") {
		kind = "key"
	}
	return record.Actor{Kind: kind, ID: a.By, VouchedBy: "cluster"}
}

// picture is the place as it stood at one moment.
type picture struct {
	// since is from when on the place checked who makes what. The zero time: trust none.
	since    time.Time
	readers  map[string]bool
	runs     map[string]Run
	keepers  map[string]string
	accesses map[string][]Access
	// unread are the ConfigMaps of runs that cannot be read, and twice the ids that two runs have. unsure are the
	// keys that belong to such a run, or to two.
	unread []string
	twice  map[string]bool
	unsure map[string]bool
}

// certain is false for a key of which this picture cannot say whose it is, or that it is nobody's. A place that does not say
// since when it is trusted can have lost all the rest too.
func (p *picture) certain(pin string) bool {
	return !p.since.IsZero() && len(p.unread) == 0 && !p.unsure[pin]
}

// Keeper finds the keeper that has a key. It has the form of [intake.Keepers]. With an error the key can be the one of
// a keeper whose run cannot be read now, so nobody tells it that another one has taken over.
func (d *Directory) Keeper(ctx context.Context, pin string) (out intake.Keeper, there bool, err error) {
	sure := true
	err = d.look(ctx, func(p *picture) bool {
		run, known := p.keepers[pin]
		out, there, sure = intake.Keeper{Run: run, Number: p.runs[run].keeper}, known, known || p.certain(pin)
		return known
	})
	if err == nil && !sure {
		err = errUnsure
	}
	return out, there && err == nil, err
}

// Accesses gives what a key may do now. Several of one run have the same maker. None: nobody knows the key.
func (d *Directory) Accesses(ctx context.Context, pin string) (out []Access, err error) {
	sure := true
	err = d.look(ctx, func(p *picture) bool {
		out, sure = nil, p.certain(pin)
		first := map[string]string{}
		for _, a := range p.accesses[pin] {
			if !d.now().Before(a.Expires) {
				continue
			}
			// Anybody can put the public key of somebody else into an access of his own. In a run the key stands for
			// whoever named it first, so nobody acts under the name of another, and nobody shuts another one out.
			if by, known := first[a.Run]; known && by != a.By {
				continue
			}
			first[a.Run] = a.By
			out = append(out, a)
		}
		return len(out) > 0
	})
	switch {
	case err != nil:
		return nil, err
	case len(out) == 0 && !sure:
		return nil, errUnsure
	}
	return out, nil
}

// Origin says who made a run, for a core that hears of it for the first time. It has the form of [core.Options].
func (d *Directory) Origin(ctx context.Context, run string) (core.Origin, error) {
	var found Run
	var there, sure bool
	var since time.Time
	err := d.look(ctx, func(p *picture) bool {
		found, there = p.runs[run]
		sure = there || len(p.unread) == 0 && !p.twice[run]
		since = p.since
		return there && !since.IsZero()
	})
	switch {
	case err != nil:
		return core.Origin{}, &intake.Fault{Code: intake.CodeUnavailable, Message: "nobody can tell now who made this run"}
	case since.IsZero():
		return core.Origin{}, &intake.Fault{Code: intake.CodeUnavailable, Message: "nobody knows since when this place is trusted, so no run begins"}
	case !sure:
		return core.Origin{}, &intake.Fault{Code: intake.CodeUnavailable, Message: "what the place says about this run cannot be read"}
	case !there:
		return core.Origin{}, &intake.Fault{Code: intake.CodeRefused, Message: "the place does not know this run"}
	case found.Created.Before(since):
		return core.Origin{}, &intake.Fault{Code: intake.CodeRefused, Message: "the run was made before the place was trusted, or nobody says when"}
	}
	return core.Origin{Creator: found.Creator, Created: found.Created, Request: found.Request,
		StartBefore: found.StartBefore, StartOnce: found.StartOnce, Resumes: found.Resumes}, nil
}

// Listing is all runs whose object is there.
type Listing struct {
	Runs map[string]Run
	// Unread are the names of the ConfigMaps that cannot be read. Each stands for a run whose id nobody knows.
	Unread []string
	// Twice are the ids that more than one run has. They are not in Runs.
	Twice []string
	// Doubtful: the place does not say since when it is trusted, so what it does not list can be there all the same.
	Doubtful bool
}

// Gone is true when it is certain that the run has no object any more.
func (l Listing) Gone(run string) bool {
	_, there := l.Runs[run]
	return !there && !l.Doubtful && len(l.Unread) == 0 && !slices.Contains(l.Twice, run)
}

// Runs gives all runs, and names what it cannot tell. An error means that nobody knows, and never that there are none.
func (d *Directory) Runs(ctx context.Context) (Listing, error) {
	var out Listing
	err := d.look(ctx, func(p *picture) bool {
		out = Listing{Runs: p.runs, Unread: p.unread, Twice: slices.Sorted(maps.Keys(p.twice)), Doubtful: p.since.IsZero()}
		return true
	})
	return out, err
}

// Refresh reads the place, or waits for the read that is on its way. Whoever runs the core calls it every few seconds,
// so that a request does not wait.
func (d *Directory) Refresh(ctx context.Context) error {
	d.mu.Lock()
	r := d.read()
	d.mu.Unlock()
	select {
	case <-r.done:
		return r.err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// look asks the newest picture. When it is old, or found is false for it, it is read again, but not more often than
// once in a moment. A read that hangs holds nobody: after its grace the last picture answers, as long as it is not
// stale, and it never answers "there is none".
func (d *Directory) look(ctx context.Context, found func(*picture) bool) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.young(fresh) && found(d.last) {
		return nil
	}
	// complete: the newest read came to an end and was good, so what is not in the picture is not there.
	complete := !d.failed
	if d.running != nil || d.now().Sub(d.tried).Abs() >= again {
		r := d.read()
		d.mu.Unlock()
		select {
		case <-r.done:
		case <-r.late:
		case <-ctx.Done():
		}
		d.mu.Lock()
		select {
		case <-r.done:
			complete = r.err == nil
		default:
			complete = false
		}
	}
	if ctx.Err() != nil {
		return errors.Join(ErrUnknown, ctx.Err())
	}
	if !d.young(stale) || !found(d.last) && !(complete && d.young(fresh)) {
		return ErrUnknown
	}
	return nil
}

// young is false also when the clock went back.
func (d *Directory) young(most time.Duration) bool {
	age := d.now().Sub(d.good)
	return d.last != nil && age >= 0 && age <= most
}

// read gives the read that is on its way, and starts one when there is none. d.mu is held.
func (d *Directory) read() *reading {
	if d.running != nil {
		return d.running
	}
	r := &reading{late: make(chan struct{}), done: make(chan struct{})}
	d.running = r
	begun := d.now()
	timer := time.AfterFunc(grace, func() { close(r.late) })
	go func() {
		defer timer.Stop()
		ctx, cancel := context.WithTimeout(context.Background(), longest)
		defer cancel()
		raw, err := d.source.Read(ctx)
		var p *picture
		var faults []string
		if err == nil {
			p, faults = pictureOf(raw)
		}
		d.mu.Lock()
		defer d.mu.Unlock()
		d.running, d.tried, d.failed, r.err = nil, d.now(), err != nil, err
		if err != nil {
			d.tell("the place outside was not read", err.Error())
		} else {
			d.last, d.good = p, begun
			d.tell("the place outside has faults", strings.Join(faults, "; "))
		}
		close(r.done)
	}()
	return r
}

// tell writes a trouble once, until it is another one.
func (d *Directory) tell(what, detail string) {
	if detail != d.told && detail != "" {
		d.log.Error(what, "error", cut(detail, 1000))
	}
	d.told = detail
}

type runFile struct {
	ID        string    `json:"id"`
	UID       string    `json:"uid"`
	CreatedBy string    `json:"created_by"`
	CreatedAt time.Time `json:"created_at"`
	Request   string    `json:"request_digest"`
	// StartBefore and StartOnce are not there when the request does not name them.
	StartBefore time.Time       `json:"start_before"`
	StartOnce   string          `json:"start_once"`
	Keeper      int64           `json:"keeper"`
	Run         json.RawMessage `json:"run"`
	KeeperKey   string          `json:"keeper_key"`
	// KeeperAddress is where the keeper takes the live calls: host:port.
	KeeperAddress string `json:"keeper_address"`
	KeeperEnd     *struct {
		LogWhole bool `json:"log_whole"`
	} `json:"keeper_end"`
	Files *struct {
		Bytes  int64  `json:"bytes"`
		Digest string `json:"digest"`
	} `json:"files"`
	Access []struct {
		Name      string    `json:"name"`
		PublicKey string    `json:"public_key"`
		Role      string    `json:"role"`
		CreatedBy string    `json:"created_by"`
		CreatedAt time.Time `json:"created_at"`
		ExpiresAt time.Time `json:"expires_at"`
	} `json:"access"`
}

type accessObject struct {
	Metadata struct {
		Name              string    `json:"name"`
		CreationTimestamp time.Time `json:"creationTimestamp"`
		DeletionTimestamp string    `json:"deletionTimestamp"`
	} `json:"metadata"`
	Spec struct {
		CreatedBy    string          `json:"createdBy"`
		Run          json.RawMessage `json:"run"`
		EndedRun     string          `json:"endedRun"`
		PublicKey    string          `json:"publicKey"`
		Role         string          `json:"role"`
		ValidMinutes int64           `json:"validMinutes"`
	} `json:"spec"`
}

// mostMinutes is the longest life of an access. The kind has the same limit.
const mostMinutes = 24 * 60

// pictureOf reads what stands outside. Whatever cannot be read gives nobody a right, and takes none from others.
func pictureOf(raw Raw) (*picture, []string) {
	p := &picture{readers: map[string]bool{}, runs: map[string]Run{}, keepers: map[string]string{}, accesses: map[string][]Access{},
		twice: map[string]bool{}, unsure: map[string]bool{}}
	var faults []string
	fault := func(form string, values ...any) { faults = append(faults, fmt.Sprintf(form, values...)) }

	place := raw.Maps[mapPlace]
	if since, err := time.Parse(time.RFC3339, place[memberSince]); err == nil && since.Unix() > 0 {
		p.since = since
	} else {
		fault("the ConfigMap %s does not say since when it is trusted, so no run begins and nobody enters", mapPlace)
	}
	if text, there := place[memberReader]; there {
		var readers []string
		if err := json.Unmarshal([]byte(text), &readers); err != nil {
			fault("%s cannot be read, so nobody reads the runs of others", memberReader)
		}
		for _, name := range readers {
			p.readers[name] = name != ""
		}
	}

	var names []string
	for name := range raw.Maps {
		if strings.HasPrefix(name, mapRun) {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	shared := map[string]bool{}
	var given []struct {
		pin string
		Access
	}
	give := func(key string, a Access) {
		der, err := base64.StdEncoding.Strict().DecodeString(key)
		if err != nil || len(der) != 120 { // P-384 in a SubjectPublicKeyInfo
			fault("the access %s has no key", a.Name)
			return
		}
		pin := session.PinOfKey(der)
		given = append(given, struct {
			pin string
			Access
		}{pin, a})
	}
	for _, name := range names {
		var f runFile
		if err := json.Unmarshal([]byte(raw.Maps[name][memberRun]), &f); err != nil || !record.IsRunID(f.ID) || name != mapRun+f.UID {
			fault("%s cannot be read", name)
			p.unread = append(p.unread, name)
			continue
		}
		if _, known := p.runs[f.ID]; known {
			p.twice[f.ID] = true
			p.unsure[f.KeeperKey] = true
			fault("two runs have the id %s", f.ID)
			continue
		}
		run := Run{ID: f.ID, Creator: f.CreatedBy, Created: f.CreatedAt, Shown: f.Run,
			StartBefore: f.StartBefore, StartOnce: f.StartOnce,
			KeeperWholeEnd: f.KeeperEnd != nil && f.KeeperEnd.LogWhole}
		var shown struct {
			Resumes string `json:"resumes"`
		}
		if len(f.Run) > 0 && json.Unmarshal(f.Run, &shown) == nil && record.IsRunID(shown.Resumes) {
			run.Resumes = shown.Resumes
		}
		if runkey.IsDigest(f.Request) {
			run.Request = f.Request
		} else if f.Request != "" {
			fault("%s has a request_digest that is none, so nobody seals a secret to the run", name)
		}
		if f.Files != nil {
			if f.Files.Bytes > 0 && runkey.IsDigest(f.Files.Digest) {
				run.Upload = &Upload{Bytes: f.Files.Bytes, SHA384: strings.TrimPrefix(f.Files.Digest, "sha384:")}
			} else {
				fault("%s declares files without a size or a digest, so it gets none", name)
			}
		}
		if f.Keeper > 0 && runkey.IsDigest(f.KeeperKey) {
			run.keeper, run.pin = f.Keeper, f.KeeperKey
			if _, _, err := net.SplitHostPort(f.KeeperAddress); err == nil {
				run.KeeperKey, run.KeeperAddress = f.KeeperKey, f.KeeperAddress
			} else if f.KeeperAddress != "" {
				fault("%s has no address of its keeper", name)
			}
			if _, known := p.keepers[run.pin]; known {
				shared[run.pin], p.unsure[run.pin] = true, true
				fault("two runs have the same key of a keeper")
			}
			p.keepers[run.pin] = f.ID
		} else if f.KeeperKey != "" {
			// It has a keeper, and nobody can say which.
			fault("%s has a keeper that cannot be read", name)
			p.unread = append(p.unread, name)
		}
		p.runs[f.ID] = run
		if p.since.IsZero() || f.CreatedAt.Before(p.since) {
			continue
		}
		for _, a := range f.Access {
			if a.CreatedAt.Before(p.since) || a.ExpiresAt.After(a.CreatedAt.Add(mostMinutes*time.Minute)) || a.CreatedBy == "" {
				continue
			}
			give(a.PublicKey, Access{Run: f.ID, Name: a.Name, By: a.CreatedBy, Use: a.Role == "use", Delete: a.Role == "delete",
				made: a.CreatedAt, Expires: a.ExpiresAt})
		}
	}
	for _, text := range raw.Accesses {
		var o accessObject
		if err := json.Unmarshal(text, &o); err != nil {
			fault("an access cannot be read")
			continue
		}
		s, made := o.Spec, o.Metadata.CreationTimestamp
		_, lives := p.runs[s.EndedRun]
		if record.IsRunID(s.EndedRun) && (!lives && len(p.unread) > 0 || p.twice[s.EndedRun]) {
			// Nobody can say that this run has no object any more.
			if der, err := base64.StdEncoding.Strict().DecodeString(s.PublicKey); err == nil {
				p.unsure[session.PinOfKey(der)] = true
			}
			continue
		}
		if p.since.IsZero() || made.Before(p.since) || o.Metadata.DeletionTimestamp != "" || len(s.Run) > 0 || lives ||
			!record.IsRunID(s.EndedRun) || s.ValidMinutes < 1 || s.ValidMinutes > mostMinutes || s.CreatedBy == "" {
			continue
		}
		give(s.PublicKey, Access{Run: s.EndedRun, Name: o.Metadata.Name, By: s.CreatedBy, Use: s.Role == "use", Delete: s.Role == "delete",
			Ended: true, Reader: p.readers[s.CreatedBy], made: made, Expires: made.Add(time.Duration(s.ValidMinutes) * time.Minute)})
	}
	for id := range p.twice {
		p.unsure[p.runs[id].pin] = true
		delete(p.keepers, p.runs[id].pin)
		delete(p.runs, id)
	}
	for pin := range shared {
		delete(p.keepers, pin)
	}
	for id, run := range p.runs {
		if p.keepers[run.pin] != id {
			run.KeeperKey, run.KeeperAddress = "", ""
			p.runs[id] = run
		}
	}
	slices.SortStableFunc(given, func(a, b struct {
		pin string
		Access
	}) int {
		return cmp.Or(a.made.Compare(b.made), strings.Compare(a.Name, b.Name))
	})
	for _, g := range given {
		if p.twice[g.Run] {
			p.unsure[g.pin] = true
		} else if g.Use || g.Delete {
			p.accesses[g.pin] = append(p.accesses[g.pin], g.Access)
		}
	}
	return p, faults
}
