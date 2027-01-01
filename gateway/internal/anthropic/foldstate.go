package anthropic

import (
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
)

// This file is what the gateway's fold of finished turns needs of the
// decoder: the
// thread id and chain hashes of a request, made by the decoder's own code,
// and the thread's memory, read and changed under the decoder's lock.

// Fold is what the fold did to a forwarded request. A zero Fold
// means the body was forwarded as the agent sent it.
type Fold struct {
	// Turns is the number of turns the digest replaced.
	Turns int
	// Bytes is the number of bytes removed.
	Bytes int
	// Reason is one of wire.FoldReasons.
	Reason string
}

// Chain is the chain hash of a message: of the system prompt and every
// message up to and including it.
type Chain [32]byte

// RequestKey is what the fold needs of a request body.
type RequestKey struct {
	// ThreadID is the thread the decoder files the request under.
	ThreadID string
	// Side is true for a request without tools, which the decoder treats as
	// a side request.
	Side bool
	// Chains holds the chain hash of each message, in order.
	Chains []Chain
}

// ReadRequestKey reads a request body as the decoder does. It answers false
// for a body the decoder would refuse, and for one with more than maxMsgs
// messages when maxMsgs is above zero (it stops reading there).
func ReadRequestKey(body []byte, maxMsgs int) (RequestKey, bool) {
	if len(body) > MaxRequestBytes {
		return RequestKey{}, false
	}
	r, fault := parseRequest(body, maxMsgs)
	if fault != parseOK {
		return RequestKey{}, false
	}
	k := RequestKey{ThreadID: threadID(r.sysSum, r.msgs[0].digest), Side: !r.p.hasTools, Chains: make([]Chain, len(r.msgs))}
	for i, m := range r.msgs {
		k.Chains[i] = Chain(m.chain)
	}
	return k, true
}

// IsReminder is the decoder's rule for a text block the harness adds: it
// starts with <system-reminder> after leading space, within its first 64
// bytes. The fold uses the same rule for the start of a turn.
func IsReminder(text []byte) bool { return isReminder(text) }

// FoldView is a thread's memory as the fold decision reads it.
type FoldView struct {
	// Known is true when the thread exists and has a previous request that
	// finished with a usage. Without it the thread is not folded.
	Known bool
	// Since is the time from the previous request's start to now.
	Since time.Duration
	// Lifetime is how long the previous request's cache write lives: one
	// hour when it wrote one-hour tokens, else five minutes.
	Lifetime time.Duration
	// Input is the previous request's input plus cache read plus cache
	// write tokens; Window the context window the decoder used for it.
	Input, Window int64
	// Points are the thread's fold points, newest last.
	Points []FoldPoint

	th  *thread
	gen uint64
}

// Cache lifetimes.
const (
	CacheLifetime   = 5 * time.Minute
	CacheLifetime1h = time.Hour
)

// MaxFoldPoints is the most fold points a thread keeps; a new one drops the
// oldest. See thread.folds for why there are several.
const MaxFoldPoints = 4

// FoldPoint is a fold point: K is the index of the first message kept after
// the digest, Chain the chain hash of message K-1 of the original request it
// was made from, and Mode the fold mode it was made in.
type FoldPoint struct {
	K     int
	Chain Chain
	Mode  string
}

// Match returns the fold point a request carries: one made in mode whose
// chain hash the request has at index K-1. When several match, the one with
// the latest index wins.
func (v FoldView) Match(chains []Chain, mode string) (FoldPoint, bool) {
	var best FoldPoint
	found := false
	for _, p := range v.Points {
		if p.K < 1 || p.K >= len(chains) || chains[p.K-1] != p.Chain || p.Mode != mode {
			continue
		}
		if !found || p.K > best.K {
			best, found = p, true
		}
	}
	return best, found
}

// FoldView returns the memory of a thread at now. A thread the decoder does
// not hold gives a zero view.
func (d *Decoder) FoldView(threadID string, now time.Time) FoldView {
	d.mu.Lock()
	defer d.mu.Unlock()
	th, ok := d.threads[threadID]
	if !ok {
		return FoldView{}
	}
	v := FoldView{Points: append([]FoldPoint(nil), th.folds...), th: th, gen: th.foldGen}
	p := th.prev
	if !p.has || th.side || now.Before(th.foldOff) {
		return v
	}
	v.Known = true
	v.Since = now.Sub(p.start)
	v.Lifetime = CacheLifetime
	if p.oneHour {
		v.Lifetime = CacheLifetime1h
	}
	v.Input, v.Window = p.input, p.window
	return v
}

// AddFold adds a fold point to the thread of v, as its newest; the same
// point made before moves to the newest place, and over MaxFoldPoints the
// oldest is dropped. It changes nothing and answers false when the thread
// was evicted or its fold points changed since v was read, so two requests
// of one thread that decide at once cannot both change them.
func (d *Decoder) AddFold(v FoldView, p FoldPoint) bool {
	if v.th == nil || p.K < 1 {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	th := v.th
	if d.threads[th.id] != th || th.foldGen != v.gen {
		return false
	}
	kept := make([]FoldPoint, 0, MaxFoldPoints+1)
	for _, q := range th.folds {
		if q != p {
			kept = append(kept, q)
		}
	}
	kept = append(kept, p)
	if len(kept) > MaxFoldPoints {
		kept = kept[len(kept)-MaxFoldPoints:]
	}
	th.folds = kept
	th.foldGen++
	return true
}

// FoldCoolOff is how long a thread goes unfolded after upstream refused a
// folded body of it.
const FoldCoolOff = time.Hour

// DropFolds forgets the fold points of the thread of v and turns its fold
// off until now plus FoldCoolOff. The proxy calls it when upstream answered a
// folded body with a 4xx other than 429. A thread evicted since v was read
// is left alone.
func (d *Decoder) DropFolds(v FoldView, now time.Time) {
	if v.th == nil {
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	th := v.th
	if d.threads[th.id] != th {
		return
	}
	th.folds = nil
	th.foldGen++
	th.foldOff = now.Add(FoldCoolOff)
}

// StartFolded is Start for a request whose forwarded body was folded: the
// decoder reads the original body and puts f on the context event.
func (a Adapter) StartFolded(contentLength int64, coding string, encoded bool, h httpcanon.Header, f Fold, at time.Time) *Call {
	info := infoOf(contentLength, coding, encoded, h)
	info.Fold = f
	return a.D.Begin(info, at)
}
