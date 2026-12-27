package browser

import (
	"encoding/json"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// LockWait is how long a held agent command waits for the person to give
// the browser back.
const LockWait = 120 * time.Second

// HostSilence is how long the lock outlives the host's last heartbeat (a
// browserLock with held true and the lock's epoch). A host that sends none for
// this long is taken as gone, and the lock is given back. The daemon
// sends the heartbeat well within it.
const HostSilence = 10 * time.Second

// HostCallWait bounds a host handler that waits on Chromium, so a hung page
// cannot stop the host's messages. 30 s.
const HostCallWait = 30 * time.Second

// deadEpochsKept is how many epochs the guest remembers as given back.
const deadEpochsKept = 64

// The guest's own steps about the lock. Their detail is a method of
// the method by name, or a count.
const (
	heldTimedOut = "Aviary.heldTimedOut"
	heldRefused  = "Aviary.heldRefused"
	heldReleased = "Aviary.heldReleased"
)

// errHeld is the CDP error of a held command whose wait ran out.
var errHeld = &CDPError{Code: -32000, Message: "The person holds the browser. Try again later."}

// Clock makes timers. Tests inject a fake one, so no test waits on the wall
// clock.
type Clock interface {
	AfterFunc(d time.Duration, f func()) Timer
}

// Timer is a timer of a Clock.
type Timer interface {
	Stop() bool
}

type realClock struct{}

func (realClock) AfterFunc(d time.Duration, f func()) Timer { return time.AfterFunc(d, f) }

// readOnlyMethods pass the lock: they
// read the page or the browser and change nothing the person sees. Every
// other agent command waits while the person holds the browser, so a method
// Chromium adds later is held too.
var readOnlyMethods = map[string]bool{
	// It only releases a pause, and no agent can make one any more (noWait); the page then runs as it would with no agent.
	"Runtime.runIfWaitingForDebugger":     true,
	"Browser.getVersion":                  true,
	"DOM.getDocument":                     true,
	"DOM.getFlattenedDocument":            true,
	"DOM.getBoxModel":                     true,
	"DOM.getContentQuads":                 true,
	"DOM.getAttributes":                   true,
	"DOM.getOuterHTML":                    true,
	"DOM.getNodeForLocation":              true,
	"DOM.getFrameOwner":                   true,
	"DOM.getSearchResults":                true,
	"DOM.querySelector":                   true,
	"DOM.querySelectorAll":                true,
	"DOM.describeNode":                    true,
	"DOM.requestChildNodes":               true,
	"Accessibility.getFullAXTree":         true,
	"Accessibility.getPartialAXTree":      true,
	"Accessibility.getChildAXNodes":       true,
	"Accessibility.getRootAXNode":         true,
	"Accessibility.getAXNodeAndAncestors": true,
	"Accessibility.queryAXTree":           true,
	"Page.captureScreenshot":              true,
	"Page.getNavigationHistory":           true,
	"Page.getFrameTree":                   true,
	"Page.getLayoutMetrics":               true,
	"Target.getTargets":                   true,
	"Target.getTargetInfo":                true,
	"Target.attachToTarget":               true,
	"Target.detachFromTarget":             true,
	"Target.setDiscoverTargets":           true,
	"Runtime.getProperties":               true,
	"Runtime.releaseObject":               true,
	"Runtime.releaseObjectGroup":          true,
	"Runtime.getIsolateId":                true,
	"Network.getResponseBody":             true,
	"Page.getResourceTree":                true,
	"Page.getAppManifest":                 true,
	"Performance.getMetrics":              true,
	"CSS.getComputedStyleForNode":         true,
	"CSS.getMatchedStylesForNode":         true,
}

// subscribeDomains are the domains whose enable and disable only subscribe to
// events. Fetch.enable is not one: it pauses the person's requests.
var subscribeDomains = map[string]bool{
	"Page": true, "Network": true, "Runtime": true, "DOM": true, "CSS": true, "Accessibility": true,
	"Log": true, "Inspector": true, "Performance": true,
}

// held reports whether the lock holds an agent command (amended).
func held(method string, _ json.RawMessage) bool {
	if readOnlyMethods[method] {
		return false
	}
	if domain, verb, ok := strings.Cut(method, "."); ok && (verb == "enable" || verb == "disable") {
		return !subscribeDomains[domain]
	}
	return true
}

// heldStepMethods are the agent commands of the first list of held commands, beside every
// Input.* and the two Runtime calls with userGesture. They change what the
// person sees and make a browserEvent.
var heldStepMethods = map[string]bool{
	"Page.navigate":               true,
	"Page.reload":                 true,
	"Page.navigateToHistoryEntry": true,
	"Target.createTarget":         true,
	"Target.closeTarget":          true,
	"Target.activateTarget":       true,
	"DOM.setFileInputFiles":       true,
	"Page.handleJavaScriptDialog": true,
	// The agent's answer to a sign-in request is held like its answers to
	// choosers and dialogs.
	"Fetch.continueWithAuth": true,
}

// stepMethod reports whether an agent command is a step of the trace.
func stepMethod(method string) bool {
	switch {
	case strings.HasPrefix(method, "Input."), heldStepMethods[method], scriptMethods[method]:
		return true
	}
	return false
}

// heldName is the method of a held command as the trace may show it: a
// known CDP method by name, any other as "other", so the agent cannot write
// its own text into the detail.
func heldName(method string) string {
	switch {
	case heldStepMethods[method], tracedMethods[method],
		scriptMethods[method], method == "Input.dispatchMouseEvent",
		method == "Input.dispatchKeyEvent", method == "Input.dispatchTouchEvent",
		method == "Input.insertText":
		return method
	}
	return "other"
}

// heldCommand is an agent command that waits for the lock's release.
type heldCommand struct {
	c     *client
	m     agentMessage
	timer Timer
}

// holdLocked queues an agent command until the lock is released or LockWait
// passes. b.mu is held.
func (b *Browser) holdLocked(c *client, m agentMessage) {
	switch {
	case c.heldBytes+len(m.params) > HeldBytesPerClient:
		// Past the byte cap the connection ends.
		c.reply(m.id, nil, errHeldFull)
		b.heldStepLocked(heldRefused, m, heldName(m.method))
		c.close()
		return
	case c.heldN >= HeldPerClient:
		c.reply(m.id, nil, errHeldFull)
		b.heldStepLocked(heldRefused, m, heldName(m.method))
		return
	}
	h := &heldCommand{c: c, m: m}
	h.timer = b.clock.AfterFunc(LockWait, func() { b.expire(h) })
	c.heldN++
	c.heldBytes += len(m.params)
	b.held = append(b.held, h)
}

// unholdLocked takes h off its client's counts.
func unholdLocked(h *heldCommand) {
	h.c.heldN--
	h.c.heldBytes -= len(h.m.params)
}

// expire fails a held command whose wait ran out.
func (b *Browser) expire(h *heldCommand) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for i, x := range b.held {
		if x == h {
			b.held = append(b.held[:i], b.held[i+1:]...)
			unholdLocked(h)
			b.uploads.drop(h.m.staged)
			h.c.reply(h.m.id, nil, errHeld)
			b.heldStepLocked(heldTimedOut, h.m, heldName(h.m.method))
			return
		}
	}
}

// heldStepLocked writes the guest's step about a held command.
func (b *Browser) heldStepLocked(method string, m agentMessage, detail string) {
	b.emitLocked(proto.BrowserEvent{Actor: "agent", Method: method, Target: b.stepTargetLocked(m), Detail: detail})
}

// setLockLocked takes or gives back the lock. On release the held commands
// go to Chromium in the order they came, after one step that counts them.
func (b *Browser) setLockLocked(on bool) {
	was := b.locked
	b.locked = on
	if on {
		if !was {
			b.takeSetupLocked()
		}
		return
	}
	if was {
		b.giveSetupLocked()
	}
	queue := b.held
	b.held = nil
	sent := 0
	for _, h := range queue {
		h.timer.Stop()
		unholdLocked(h)
		if h.c.isClosed() {
			b.uploads.drop(h.m.staged)
			continue
		}
		sent++
	}
	if sent > 0 {
		b.emitLocked(proto.BrowserEvent{Actor: "agent", Method: heldReleased, Detail: strconv.Itoa(sent)})
	}
	for _, h := range queue {
		if h.c.isClosed() {
			continue
		}
		// The person may have answered while it was held.
		if !b.agentPromptLocked(h.c, h.m) {
			if h.m.method == "Target.createTarget" {
				b.makeRoomLocked()
			}
			b.forwardLocked(h.c, h.m)
		}
	}
}

// dropHeldLocked forgets the held commands of c, or all when c is nil.
func (b *Browser) dropHeldLocked(c *client) {
	kept := b.held[:0]
	for _, h := range b.held {
		if c == nil || h.c == c {
			h.timer.Stop()
			unholdLocked(h)
			b.uploads.drop(h.m.staged)
			continue
		}
		kept = append(kept, h)
	}
	b.held = kept
	b.setup.dropEvents(c)
}

// silenceTimer gives the lock back when the host sent no heartbeat for
// HostSilence. Every heartbeat replaces it.
type silenceTimer struct {
	t Timer
}

// hostLock is the host's browserLock. A held lock with a new
// epoch is the person's Take control; with the lock's epoch it is the
// heartbeat. An epoch the guest gave back never locks again.
func (b *Browser) hostLock(m proto.BrowserLock) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !m.Held {
		if b.locked {
			b.releaseLocked("host")
		}
		return
	}
	if slices.Contains(b.deadEpochs, m.Epoch) {
		return // an old heartbeat, or one that came after the guest let go
	}
	b.stopSilenceLocked()
	b.armSilenceLocked()
	if b.locked && b.lockEpoch == m.Epoch {
		return
	}
	if b.locked {
		b.markDeadLocked(b.lockEpoch)
	}
	b.lockEpoch = m.Epoch
	b.setLockLocked(true)
	b.lockStateLocked(true, "taken")
}

// releaseLocked gives the lock back for reason and tells the host before any
// held command runs. The epoch never locks again.
func (b *Browser) releaseLocked(reason string) {
	b.stopSilenceLocked()
	b.markDeadLocked(b.lockEpoch)
	if reason != "" {
		b.lockStateLocked(false, reason)
	}
	b.setLockLocked(false)
}

func (b *Browser) markDeadLocked(epoch int64) {
	if epoch < 1 || slices.Contains(b.deadEpochs, epoch) {
		return
	}
	if len(b.deadEpochs) == deadEpochsKept {
		b.deadEpochs = b.deadEpochs[1:]
	}
	b.deadEpochs = append(b.deadEpochs, epoch)
}

func (b *Browser) lockStateLocked(held bool, reason string) {
	if b.host == nil || b.lockEpoch < 1 {
		return
	}
	b.host.queue(proto.BrowserLockState{Held: held, Epoch: b.lockEpoch, Reason: reason}, nil)
}

func (b *Browser) armSilenceLocked() {
	st := &silenceTimer{}
	st.t = b.clock.AfterFunc(HostSilence, func() { b.silent(st) })
	b.silence = st
}

func (b *Browser) stopSilenceLocked() {
	if b.silence != nil {
		b.silence.t.Stop()
		b.silence = nil
	}
}

// silent runs when the host sent no heartbeat for HostSilence. While a host
// handler runs (it may wait on Chromium), the host is not taken as quiet: its
// heartbeats wait to be read.
func (b *Browser) silent(st *silenceTimer) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.silence != st {
		return // stopped or replaced while this one fired
	}
	b.silence = nil
	if !b.locked {
		return
	}
	if b.hostBusy > 0 {
		b.armSilenceLocked()
		return
	}
	b.logf("host: no heartbeat for %s; the person's lock is given back", HostSilence)
	b.releaseLocked("host quiet")
}

// stepTargetLocked is the target an agent command works on, as its step
// shows it.
func (b *Browser) stepTargetLocked(m agentMessage) string {
	if s := b.sessions[m.sessionID]; m.sessionID != "" && s != nil {
		return s.target
	}
	var p struct {
		TargetID string `json:"targetId"`
	}
	_ = json.Unmarshal(m.params, &p)
	return p.TargetID
}
