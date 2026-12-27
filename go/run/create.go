package run

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"io"
	"sync"
	"time"
)

// KeepKeys is how long an idempotency key is kept, also when the run is over long before.
const KeepKeys = 24 * time.Hour

// Claim is a run together with the key under which it was created.
type Claim struct {
	// Caller is who created it. A key belongs to its caller, so two callers never meet.
	Caller Actor
	Key    string
	// Digest is over the canonical request.
	Digest  string
	Request Request
	// Run is the first answer.
	Run Run
}

// Runs keeps runs by the keys of their callers. A claim counts for KeepKeys from the creation of its run.
type Runs interface {
	// Find returns the claim of caller and key that counts at the time now, if there is one.
	Find(ctx context.Context, caller Actor, key string, now time.Time) (c Claim, found bool, err error)
	// Create makes the run of c and keeps c, both or neither. When there is a claim that counts, it makes
	// nothing and returns that claim, and false. All this is one step: of two calls at the same time one
	// makes a run and the other gets its claim. An error keeps nothing, so the key can be used again.
	Create(ctx context.Context, c Claim) (kept Claim, fresh bool, err error)
}

// Creator carries out createRun.
type Creator struct {
	Runs  Runs
	Clock Clock
	// Place says what is offered now.
	Place func() Place
	// Random is where run ids come from. Without it, the system's.
	Random io.Reader
}

// Create makes a run, or finds the one that the same caller made with the same key. replay says that
// it was found; nothing was started then.
func (c *Creator) Create(ctx context.Context, caller Actor, key string, body []byte) (r Run, replay bool, err error) {
	if check(api().API.Components.Parameters["IdempotencyKey"].Schema, key, "") != nil {
		return Run{}, false, badMember("idempotency-key", "it does not have the right form")
	}
	req, digest, err := ParseRequest(body)
	if err != nil {
		return Run{}, false, err
	}
	now := c.Clock.Now()
	// Looked for first: a repeat gets the first answer also when the place offers less by now.
	if kept, found, err := c.Runs.Find(ctx, caller, key, now); err != nil {
		return Run{}, false, err
	} else if found {
		return answer(kept, digest)
	}
	place := c.Place()
	if err := CheckOffer(req, place); err != nil {
		return Run{}, false, err
	}
	level, err := LevelOf(req, place)
	if err != nil {
		return Run{}, false, err
	}
	id, err := c.newID(now)
	if err != nil {
		return Run{}, false, err
	}
	first := Run{
		ID: id, Title: req.Title, Labels: req.Labels,
		State: Preparing, StateSince: timeOf(now), CreatedAt: timeOf(now), CreatedBy: caller,
		Program: req.Program, Interaction: req.Interaction, Life: req.Life, Level: level,
		IdleMinutes: idleMinutes(req, place), Resumes: req.Resumes,
	}
	kept, fresh, err := c.Runs.Create(ctx, Claim{Caller: caller, Key: key, Digest: digest, Request: req, Run: first})
	if err != nil {
		return Run{}, false, err
	}
	if fresh {
		return first, false, nil
	}
	return answer(kept, digest)
}

func answer(kept Claim, digest string) (Run, bool, error) {
	if kept.Digest != digest {
		return Run{}, false, refuse(IdempotencyConflict, nil, "The key was used for another content.")
	}
	return kept.Run, true, nil
}

func idleMinutes(r Request, p Place) int {
	if r.Life != LifeSession {
		return 0
	}
	if r.IdleMinutes > 0 {
		return r.IdleMinutes
	}
	return p.Limits.IdleMinutes
}

const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

// newID returns `run_` and a ULID: the time in milliseconds and 80 random bits.
func (c *Creator) newID(now time.Time) (string, error) {
	random := c.Random
	if random == nil {
		random = rand.Reader
	}
	var b [16]byte
	ms := uint64(now.UnixMilli())
	for i := range 6 {
		b[i] = byte(ms >> (40 - 8*i))
	}
	if _, err := io.ReadFull(random, b[6:]); err != nil {
		return "", refuse(InternalError, nil, "There are no random numbers.")
	}
	// 128 bits as 26 letters of five bits, the first of them with only three.
	out := make([]byte, 26)
	bits, have, at := uint(0), 2, 0 // two zero bits in front
	for _, x := range b {
		bits, have = bits<<8|uint(x), have+8
		for have >= 5 {
			have -= 5
			out[at] = crockford[bits>>have&31]
			at++
		}
		bits &= 1<<have - 1
	}
	return "run_" + string(out), nil
}

// MemoryRuns keeps runs in memory, for one process and for tests.
type MemoryRuns struct {
	mu     sync.Mutex
	claims map[string]Claim
}

func claimKey(caller Actor, key string) string {
	// JSON keeps the members apart, whatever is in them.
	b, _ := json.Marshal([]string{caller.VouchedBy, caller.VoucherID, caller.Kind, caller.ID, key})
	return string(b)
}

// Create implements Runs.
func (m *MemoryRuns) Create(_ context.Context, c Claim) (Claim, bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	now := c.Run.CreatedAt.Time
	for k, old := range m.claims {
		if !fresh(old, now) {
			delete(m.claims, k)
		}
	}
	k := claimKey(c.Caller, c.Key)
	if old, ok := m.claims[k]; ok {
		return old, false, nil
	}
	if m.claims == nil {
		m.claims = map[string]Claim{}
	}
	m.claims[k] = c
	return c, true, nil
}

// Find implements Runs.
func (m *MemoryRuns) Find(_ context.Context, caller Actor, key string, now time.Time) (Claim, bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	c, ok := m.claims[claimKey(caller, key)]
	return c, ok && fresh(c, now), nil
}

func fresh(c Claim, now time.Time) bool { return now.Sub(c.Run.CreatedAt.Time) < KeepKeys }
