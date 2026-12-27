package browser

import (
	"encoding/json"
	"slices"
	"strconv"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// While the person holds the lock, what the agent set up in its pages
// before keeps no power:
//   - its interception (Fetch.enable on a page session) is answered by the
//     proxy, unchanged, and never reaches the agent;
//   - its scripts on new documents are removed and added again at release;
//   - its bindings' calls wait until release.
//
// Script the agent already ran in a page (timers, listeners) cannot be
// stopped; that is a limit of the lock.

// The guest's steps of a lock period (one per kind, detail: the count).
const (
	lockContinuedRequests = "Aviary.lockContinuedRequests"
	lockContinuedAuth     = "Aviary.lockContinuedAuth"
	lockSkippedPauses     = "Aviary.lockSkippedPauses"
)

// Limits of what the proxy tracks for the agent. As many
// scripts per session as held commands per client, the same bytes; 4096
// paused requests per session.
const (
	ScriptsPerSession     = HeldPerClient
	ScriptBytesPerSession = HeldBytesPerClient
	PausedPerSession      = 4096
)

// errScriptsFull is the answer to an add past ScriptsPerSession: the script
// is removed again, since the lock could not take its power.
var errScriptsFull = &CDPError{Code: -32000, Message: "Too many scripts on new documents in this page."}

// agentScript is one Page.addScriptToEvaluateOnNewDocument of the agent.
type agentScript struct {
	agentID string          // the identifier the agent got
	current string          // Chromium's identifier now; "" while removed
	params  json.RawMessage // the add, without runImmediately
	adding  bool            // added again; the answer has not come
	dropped bool            // the agent removed it while it was added again
}

// heldEvent is an event for an agent that waits for the release.
type heldEvent struct {
	c   *client
	raw []byte
}

// agentSetup is under Browser.mu.
type agentSetup struct {
	scripts    map[string][]*agentScript    // by session id
	paused     map[string]map[string]string // session -> request id -> event
	events     []heldEvent                  // bindings' calls under the lock
	eventN     map[*client]int              // held events per client
	eventBytes map[*client]int              // their bytes
	requests   int                          // paused requests the proxy continued
	auths      int                          // sign-in requests the proxy answered
	dropped    int                          // binding calls over the caps
	// debug is the agent's Debugger state per session: enabled, its own
	// skip of all pauses, and whether a page is paused now.
	debug map[string]*debugState
	skips int // pauses the proxy skipped or resumed in this lock period
}

// debugState is the agent's Debugger on one session.
type debugState struct {
	enabled, skip, paused bool
}

// forget drops what the proxy tracks for a session that ended.
func (a *agentSetup) forget(sid string) {
	delete(a.scripts, sid)
	delete(a.paused, sid)
	delete(a.debug, sid)
}

func (a *agentSetup) debugOf(sid string) *debugState {
	if a.debug == nil {
		a.debug = map[string]*debugState{}
	}
	d := a.debug[sid]
	if d == nil {
		d = &debugState{}
		a.debug[sid] = d
	}
	return d
}

// reset forgets every session (Chromium stopped). The counts of the lock
// period stay until its release.
func (a *agentSetup) reset() {
	a.scripts, a.paused, a.debug = nil, nil, nil
	a.events, a.eventN, a.eventBytes = nil, nil, nil
}

// dropEvents forgets the held events of c, or all when c is nil.
func (a *agentSetup) dropEvents(c *client) {
	if c == nil {
		a.events, a.eventN, a.eventBytes = nil, nil, nil
		return
	}
	a.events = slices.DeleteFunc(a.events, func(e heldEvent) bool { return e.c == c })
	delete(a.eventN, c)
	delete(a.eventBytes, c)
}

// agentEventLocked handles an event of an agent's session. It reports true
// when the agent must not get it.
func (b *Browser) agentEventLocked(m pipeMessage, s *session, raw []byte) bool {
	switch m.Method {
	case "Fetch.requestPaused", "Fetch.authRequired":
		rid := stringParam(m.Params, "requestId")
		if rid == "" {
			return false
		}
		if b.locked {
			b.continueFetchLocked(m.SessionID, rid, m.Method)
			return true
		}
		b.trackPausedLocked(m.SessionID, rid, m.Method)
	case "Debugger.paused":
		b.setup.debugOf(m.SessionID).paused = true
		if b.locked {
			// A breakpoint the agent set before the lock.
			b.callLocked("Debugger.resume", map[string]any{}, m.SessionID, nil)
			b.setup.skips++
			return true
		}
	case "Debugger.resumed":
		b.setup.debugOf(m.SessionID).paused = false
	case "Runtime.bindingCalled":
		if b.locked {
			b.holdEventLocked(s, raw)
			return true
		}
	}
	return false
}

// trackPausedLocked notes a request the agent's interception paused, so the
// lock can let it go on if the agent has not answered by then.
func (b *Browser) trackPausedLocked(sid, rid, method string) {
	if b.setup.paused == nil {
		b.setup.paused = map[string]map[string]string{}
	}
	p := b.setup.paused[sid]
	if p == nil {
		p = map[string]string{}
		b.setup.paused[sid] = p
	}
	if len(p) < PausedPerSession {
		p[rid] = method
	}
}

// fetchAnsweredLocked forgets a paused request the agent answers, and
// notes the agent's Debugger switches.
func (b *Browser) fetchAnsweredLocked(m agentMessage) {
	switch m.method {
	case "Debugger.enable", "Debugger.disable":
		if m.sessionID != "" {
			b.setup.debugOf(m.sessionID).enabled = m.method == "Debugger.enable"
		}
	case "Debugger.setSkipAllPauses":
		if m.sessionID != "" {
			b.setup.debugOf(m.sessionID).skip = string(exactParams(m.params)["skip"]) == "true"
		}
	case "Fetch.continueRequest", "Fetch.continueResponse", "Fetch.fulfillRequest",
		"Fetch.failRequest", "Fetch.continueWithAuth":
		if p := b.setup.paused[m.sessionID]; p != nil {
			delete(p, stringParam(m.params, "requestId"))
		}
	}
}

// continueFetchLocked lets a request the agent's interception paused go on
// unchanged, and counts it for the lock period's step.
func (b *Browser) continueFetchLocked(sid, rid, method string) {
	if method == "Fetch.authRequired" {
		b.callLocked("Fetch.continueWithAuth", map[string]any{"requestId": rid,
			"authChallengeResponse": map[string]string{"response": "Default"}}, sid, nil)
		b.setup.auths++
		return
	}
	b.callLocked("Fetch.continueRequest", map[string]string{"requestId": rid}, sid, nil)
	b.setup.requests++
}

// holdEventLocked keeps a binding's call for each owner of the session until
// the release, within the caps of held commands.
func (b *Browser) holdEventLocked(s *session, raw []byte) {
	if b.setup.eventN == nil {
		b.setup.eventN, b.setup.eventBytes = map[*client]int{}, map[*client]int{}
	}
	for c := range s.owners {
		if c.heldN+b.setup.eventN[c] >= HeldPerClient ||
			c.heldBytes+b.setup.eventBytes[c]+len(raw) > HeldBytesPerClient {
			b.setup.dropped++
			continue
		}
		b.setup.eventN[c]++
		b.setup.eventBytes[c] += len(raw)
		b.setup.events = append(b.setup.events, heldEvent{c: c, raw: raw})
	}
}

// takeSetupLocked takes the power from the agent's setup when the person
// takes the lock.
func (b *Browser) takeSetupLocked() {
	for sid, list := range b.setup.scripts {
		for _, s := range list {
			if s.current != "" {
				b.callLocked("Page.removeScriptToEvaluateOnNewDocument",
					map[string]string{"identifier": s.current}, sid, nil)
				s.current = ""
			}
		}
	}
	for sid, p := range b.setup.paused {
		for rid, method := range p {
			b.continueFetchLocked(sid, rid, method)
		}
	}
	b.setup.paused = nil
	for sid, d := range b.setup.debug {
		if !d.enabled {
			continue
		}
		b.callLocked("Debugger.setSkipAllPauses", map[string]bool{"skip": true}, sid, nil)
		b.setup.skips++
		if d.paused {
			b.callLocked("Debugger.resume", map[string]any{}, sid, nil)
		}
	}
}

// giveSetupLocked gives the agent's setup back at the release, before
// the held commands go: the steps of the lock period, the held events, and
// the scripts on new documents.
func (b *Browser) giveSetupLocked() {
	for _, c := range []struct {
		method string
		n      *int
	}{{lockContinuedRequests, &b.setup.requests}, {lockContinuedAuth, &b.setup.auths},
		{lockSkippedPauses, &b.setup.skips}} {
		if *c.n > 0 {
			b.emitLocked(proto.BrowserEvent{Actor: "agent", Method: c.method, Detail: strconv.Itoa(*c.n)})
			*c.n = 0
		}
	}
	if b.setup.dropped > 0 {
		b.emitLocked(proto.BrowserEvent{Actor: "agent", Method: heldRefused, Detail: "Runtime.bindingCalled"})
		b.setup.dropped = 0
	}
	for sid, d := range b.setup.debug {
		if d.enabled && !d.skip {
			b.callLocked("Debugger.setSkipAllPauses", map[string]bool{"skip": false}, sid, nil)
		}
	}
	events := b.setup.events
	b.setup.dropEvents(nil)
	for _, e := range events {
		e.c.send(e.raw)
	}
	var again []struct {
		sid string
		s   *agentScript
	}
	for sid, list := range b.setup.scripts {
		for _, s := range list {
			if s.current == "" && !s.adding {
				again = append(again, struct {
					sid string
					s   *agentScript
				}{sid, s})
			}
		}
	}
	for _, x := range again {
		b.addScriptAgainLocked(x.sid, x.s)
	}
}

// addScriptAgainLocked adds a removed script again; its new identifier
// stands behind the agent's old one.
func (b *Browser) addScriptAgainLocked(sid string, s *agentScript) {
	s.adding = true
	b.callLocked("Page.addScriptToEvaluateOnNewDocument", s.params, sid, func(r json.RawMessage, err *CDPError) {
		s.adding = false
		id := stringParam(r, "identifier")
		tracked := slices.Contains(b.setup.scripts[sid], s)
		switch {
		case err != nil || id == "":
			b.dropScriptLocked(sid, s)
		case !tracked:
			// The session ended meanwhile; nothing is left to remove.
		case s.dropped:
			b.callLocked("Page.removeScriptToEvaluateOnNewDocument", map[string]string{"identifier": id}, sid, nil)
			b.dropScriptLocked(sid, s)
		case b.locked:
			// The person took the lock again while it was added.
			b.callLocked("Page.removeScriptToEvaluateOnNewDocument", map[string]string{"identifier": id}, sid, nil)
		default:
			s.current = id
		}
	})
}

// dropScriptLocked stops tracking s. It makes a new slice, so a loop over
// the old one is not disturbed.
func (b *Browser) dropScriptLocked(sid string, s *agentScript) {
	list := b.setup.scripts[sid]
	kept := make([]*agentScript, 0, len(list))
	for _, x := range list {
		if x != s {
			kept = append(kept, x)
		}
	}
	if len(kept) == 0 {
		delete(b.setup.scripts, sid)
		return
	}
	b.setup.scripts[sid] = kept
}

// scriptAddedLocked tracks a script Chromium added for the agent. Under the
// lock it is removed at once. Past the caps it is removed and the agent
// gets an error.
func (b *Browser) scriptAddedLocked(p *pending, result json.RawMessage) *CDPError {
	id := stringParam(result, "identifier")
	if id == "" || p.sid == "" || b.sessions[p.sid] == nil {
		return nil
	}
	ps := exactParams(p.params)
	delete(ps, "runImmediately") // it ran once when added; not again
	params, err := json.Marshal(ps)
	if err != nil {
		params = p.params
	}
	list := b.setup.scripts[p.sid]
	size := len(params)
	for _, s := range list {
		size += len(s.params)
	}
	if len(list) >= ScriptsPerSession || size > ScriptBytesPerSession {
		b.callLocked("Page.removeScriptToEvaluateOnNewDocument", map[string]string{"identifier": id}, p.sid, nil)
		return errScriptsFull
	}
	s := &agentScript{agentID: id, current: id, params: params}
	if b.locked {
		b.callLocked("Page.removeScriptToEvaluateOnNewDocument", map[string]string{"identifier": id}, p.sid, nil)
		s.current = ""
	}
	if b.setup.scripts == nil {
		b.setup.scripts = map[string][]*agentScript{}
	}
	b.setup.scripts[p.sid] = append(list, s)
	return nil
}

// removeScriptLocked puts Chromium's identifier of today behind the agent's
// identifier in its remove. It reports false when the proxy answered the
// agent itself.
func (b *Browser) removeScriptLocked(c *client, m agentMessage) (agentMessage, bool) {
	id := stringParam(m.params, "identifier")
	list := b.setup.scripts[m.sessionID]
	for _, s := range list {
		if s.agentID != id {
			continue
		}
		switch {
		case s.adding:
			s.dropped = true
			c.reply(m.id, nil, nil)
			return m, false
		case s.current == "":
			b.dropScriptLocked(m.sessionID, s)
			c.reply(m.id, nil, nil)
			return m, false
		}
		b.dropScriptLocked(m.sessionID, s)
		ps := exactParams(m.params)
		if ps == nil {
			ps = map[string]json.RawMessage{}
		}
		ps["identifier"], _ = json.Marshal(s.current)
		if raw, err := json.Marshal(ps); err == nil {
			m.params = raw
		}
		return m, true
	}
	// Chromium's identifier of a script added again is not the agent's to
	// name: that would remove another script than the one it means.
	for _, s := range list {
		if s.current == id {
			c.reply(m.id, nil, nil)
			return m, false
		}
	}
	return m, true
}
