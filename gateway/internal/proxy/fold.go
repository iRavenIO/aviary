package proxy

import (
	"net/http"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
	"github.com/iRavenIO/aviary/gateway/internal/fold"
	"github.com/iRavenIO/aviary/gateway/internal/modelcheck"
)

// The fold of finished turns. It runs only when the start message turned it on, only on a
// Messages request that passed the model API check, and only with the run's
// decoder, which holds each thread's memory. On any doubt the original bytes
// are forwarded.

// Bounds of the fold decision.
const (
	// FoldMinGain is the fewest bytes a new fold point must remove beyond
	// what the request's kept fold point already removes.
	FoldMinGain = 32 << 10
	// FoldFullPercent is the share of the context window above which the
	// previous request counts as full.
	FoldFullPercent = 60
)

// foldedBody is a request whose forwarded body differs from the one the
// agent sent. body is nil when nothing was folded.
type foldedBody struct {
	orig, body []byte
	mark       anthropic.Fold
	view       anthropic.FoldView
}

// foldDecoder returns the run's Anthropic decoder, or nil when decoding is
// off.
func (t *tapper) foldDecoder() *anthropic.Decoder {
	if t == nil || t.off || !t.decode {
		return nil
	}
	if a, ok := t.decoders[anthropic.Schema].(anthropicDecoder); ok {
		return a.D
	}
	return nil
}

// foldRequest decides the fold of a checked request body. It returns the
// folded body, or ok false to forward body unchanged. The folded copy is
// counted in the body budget (ex.bodyHeld) while it is held.
func (ex *exchange) foldRequest(body []byte) (foldedBody, bool) {
	s, req, d := ex.st.s, ex.req, ex.d
	// No fold code reads the body unless the setting is on.
	mode, _ := s.fold.Load().(fold.Mode)
	if mode != fold.ModeRules && mode != fold.ModeModel {
		return foldedBody{}, false
	}
	s.foldRuns.Add(1)
	if _, path := d.ModelGateway.Call("", req.Path); d.Schema != anthropic.Schema || req.Method != anthropic.Method || path != anthropic.Path {
		return foldedBody{}, false
	}
	if len(body) > fold.MaxBodyBytes {
		return foldedBody{}, false
	}
	dec := s.tap.foldDecoder()
	if dec == nil {
		return foldedBody{}, false
	}
	key, ok := anthropic.ReadRequestKey(body, fold.MaxMessages)
	if !ok || key.Side {
		return foldedBody{}, false
	}
	// Ask the thread first: most requests can be neither folded at a new
	// point nor at one the thread holds, and then the body is not scanned.
	v := dec.FoldView(key.ThreadID, s.cfg.Now())
	if !v.Known {
		return foldedBody{}, false
	}
	match, matched := v.Match(key.Chains, string(mode))
	reason := ""
	switch {
	case v.Since > v.Lifetime:
		reason = "expired"
	case v.Window > 0 && v.Input > v.Window*FoldFullPercent/100:
		reason = "full"
	}
	if !matched && reason == "" {
		return foldedBody{}, false
	}
	l, ok := fold.Scan(body)
	if !ok || !l.HasTools || len(l.Messages) != len(key.Chains) {
		return foldedBody{}, false
	}
	// The folded copy is smaller than body: hold body's size in the budget
	// now, give back the rest once its size is known.
	held := int64(len(body))
	if s.bodies.acquire(held, 0) != nil {
		return foldedBody{}, false
	}
	f, ok := ex.foldAt(body, l, key, v, match, matched, reason, mode)
	if !ok {
		s.bodies.release(held)
		return foldedBody{}, false
	}
	s.bodies.release(held - int64(len(f.body)))
	ex.bodyHeld += int64(len(f.body))
	return f, true
}

// foldAt makes the folded body: at a new fold point when reason names a
// trigger and it removes at least FoldMinGain bytes more than the fold point
// the request carries, else at that kept point.
func (ex *exchange) foldAt(body []byte, l fold.Layout, key anthropic.RequestKey, v anthropic.FoldView,
	match anthropic.FoldPoint, matched bool, reason string, mode fold.Mode) (foldedBody, bool) {
	dec := ex.st.s.tap.foldDecoder()
	var kept foldedBody
	keptOK := false
	if matched {
		if out, st, ok := fold.Apply(body, l, match.K, mode); ok && ex.foldChecked(body, out) {
			kept = foldedBody{orig: body, body: out, view: v,
				mark: anthropic.Fold{Turns: st.FoldedTurns, Bytes: st.FoldedBytes, Reason: "kept"}}
			keptOK = true
		}
	}
	if reason != "" {
		if ks := fold.Boundaries(l, fold.MinKeepTurns); len(ks) > 0 && (!matched || ks[len(ks)-1] != match.K) {
			k := ks[len(ks)-1]
			base := len(body)
			if keptOK {
				base = len(kept.body)
			}
			out, st, ok := fold.Apply(body, l, k, mode)
			if ok && base-len(out) >= FoldMinGain && ex.foldChecked(body, out) {
				if !dec.AddFold(v, anthropic.FoldPoint{K: k, Chain: key.Chains[k-1], Mode: string(mode)}) {
					// Another request of the thread changed its fold points
					// first: this one goes as it was sent.
					return foldedBody{}, false
				}
				return foldedBody{orig: body, body: out, view: v, mark: anthropic.Fold{Turns: st.FoldedTurns, Bytes: st.FoldedBytes, Reason: reason}}, true
			}
		}
	}
	return kept, keptOK
}

// foldAnswered reads the status of the answer to a folded body. A 4xx other
// than 429 may be the fold's fault: the thread drops its fold points and goes
// unfolded for anthropic.FoldCoolOff. A 429 or 5xx keeps them.
func (ex *exchange) foldAnswered(status int) {
	if ex.foldView == nil || status < 400 || status > 499 || status == http.StatusTooManyRequests {
		return
	}
	if dec := ex.st.s.tap.foldDecoder(); dec != nil {
		dec.DropFolds(*ex.foldView, ex.st.s.cfg.Now())
	}
}

// foldChecked runs the model API check on a folded body. A
// folded body that holds a placeholder the original did not (one written
// with a JSON escape in a folded turn comes out plain in the digest) is
// refused too.
func (ex *exchange) foldChecked(orig, out []byte) bool {
	s, req, d := ex.st.s, ex.req, ex.d
	res := s.cfg.Schemas.Check(d.Schema, headerMap(req.Header),
		modelcheck.Credentials{PlaceholderPrefix: PlaceholderPrefix, HeaderNames: CredentialHeaders}, out)
	if !res.Allowed {
		return false
	}
	if containsPlaceholder(out) && !containsPlaceholder(orig) {
		return false
	}
	return d.Credential != "" || !containsPlaceholder(out)
}
