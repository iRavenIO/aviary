package browser

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// Limits. Nothing else settles all of them.
const (
	// PipeMessageBytes is the largest message read from Chromium's pipe.
	PipeMessageBytes = 256 << 20
	// AgentMessageBytes is the largest message an agent may send.
	AgentMessageBytes = 16 << 20
	// AgentQueue is how many messages may wait for an agent that does not
	// read; one more closes its connection, so a slow agent never stalls
	// the pipe.
	AgentQueue = 4096
	// PipeBacklogBytes is how many bytes of agent commands may wait for
	// Chromium to read; an agent above it waits.
	PipeBacklogBytes = 64 << 20
	// HostUrgent is how many dialogs may wait for the host. A dialog holds
	// its page, so there are few.
	HostUrgent = 256
	// HeldEvents is how many browserEvents wait while no host is connected.
	HeldEvents = 256
)

// CDPError is the error member of a CDP answer.
type CDPError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *CDPError) Error() string { return fmt.Sprintf("cdp error %d: %s", e.Code, e.Message) }

var (
	errNotRunning = errors.New("browser: chromium is not running")
	errEnded      = errors.New("browser: the run ended")
	errOff        = errors.New(OffMessage) //nolint:staticcheck // ST1005: the text reaches the agent as a CDP error, as written
)

// pipeMessage is one message from Chromium.
type pipeMessage struct {
	ID        *int64          `json:"id,omitempty"`
	Method    string          `json:"method,omitempty"`
	Params    json.RawMessage `json:"params,omitempty"`
	SessionID string          `json:"sessionId,omitempty"`
	Result    json.RawMessage `json:"result,omitempty"`
	Error     *CDPError       `json:"error,omitempty"`
}

// command is one message to Chromium.
type command struct {
	ID        int64           `json:"id"`
	Method    string          `json:"method"`
	Params    json.RawMessage `json:"params,omitempty"`
	SessionID string          `json:"sessionId,omitempty"`
}

// pending is a command sent to Chromium whose answer has not come.
type pending struct {
	c      *client // nil: the proxy's own call
	origID int64   // the client's id
	method string
	params json.RawMessage
	done   func(result json.RawMessage, err *CDPError) // own calls; runs with b.mu held
	// autoWant is the browser-level auto-attach an agent asked for; it
	// becomes the client's flag only when Chromium accepts.
	autoWant *bool
	autoPrev bool   // the flag before; it comes back if Chromium refuses
	sid      string // the session an agent command went to
}

// parkedAttach is a browser-level attachedToTarget that came while an
// explicit attach to its target waited: the answer that names its session
// decides its owner.
type parkedAttach struct {
	target string
	typ    string
	raw    []byte
}

// session is a CDP session (flatten mode) and who may use it.
type session struct {
	target string
	own    bool // the proxy's: no client sees or uses it
	owners map[*client]bool
	// frame is the target id of an out-of-process frame this session was
	// auto-attached to under one of the proxy's sessions.
	frame string
}

// attachWait is a Target.attachToTarget whose attachedToTarget event has not
// come.
type attachWait struct {
	p *pending
}

// Config is what a Browser needs.
type Config struct {
	// Launch starts Chromium. Nil means LaunchChromium.
	Launch Launcher
	// Clock makes the lock's timers. Nil means the wall clock.
	Clock Clock
	// Logf receives one line per event worth the console. Never typed text.
	Logf func(format string, args ...any)
	// ProfileDir is Chromium's profile folder. Empty means ProfileDir.
	ProfileDir string
	// DownloadDir is where Chromium saves downloads. Empty means
	// DownloadDir.
	DownloadDir string
	// UploadDir is the staging folder of chosen files.
	// Empty means UploadDir.
	UploadDir string
	// UploadOwner is the user and group that own the staged copies. Nil
	// means root and the group browser; -1 leaves the owner (tests).
	UploadOwner func() (uid, gid int, err error)
	// ProfileOwner is the user and group that own a restored profile. Nil
	// means the user browser; -1 leaves the owner (tests).
	ProfileOwner func() (uid, gid int, err error)
	// CloseWait is how long Chromium has to end after Browser.close before
	// it is stopped. Zero means CloseWait.
	CloseWait time.Duration
	// DecisionFile keeps the host's profile decision across a guest restart. Empty means DecisionFile when Launch is nil (the
	// real Chromium) and none otherwise, so a test never writes /run.
	DecisionFile string
}

// CloseWait is how long Chromium has to end after Browser.close, which
// writes its cookie store and profile to disk, before SIGTERM.
const CloseWait = 10 * time.Second

// RunHooks are what the run gives the browser once the guest knows it. A
// nil hook refuses what needs it.
type RunHooks struct {
	// Transfer runs work on the host's next bulk connection.
	Transfer func(ctx context.Context, work func(rw io.ReadWriter) error) error
	// Drop closes a bulk connection that waits for a transfer that was
	// refused, so a later transfer does not read it.
	Drop func()
	// Project is the run's project folder in the VM and the agent user's
	// uid and gid; ok is false before configureRun.
	Project func() (dir string, uid, gid int, ok bool)
}

// Browser is the proxy of one run's Chromium.
type Browser struct {
	cfg Config
	// startPage is the host's start page, from browserProfile
	// restore; "" is StartURL.
	startPage string
	clock     Clock
	startMu   sync.Mutex // one launch at a time

	mu        sync.Mutex
	running   bool
	ended     bool
	gen       int
	pipe      *Pipe
	exited    chan struct{} // closed when Chromium's pipe of gen ends
	out       *outQueue
	nextID    int64
	pending   map[int64]*pending
	sessions  map[string]*session
	attaching map[string][]attachWait // by target id
	parked    map[string]parkedAttach // by session id
	// closingAgents: Chromium is being closed for a save or the run's end;
	// agent connections are closed and refused.
	closingAgents int
	own           map[string]string // target id -> the proxy's session
	clients       map[*client]bool
	tabs          tabList
	agentTab      string // the page the agent works in
	closing       map[string]bool
	locked        bool
	held          []*heldCommand
	silence       *silenceTimer // releases the lock when the host goes quiet
	lockEpoch     int64         // the person's Take control the lock belongs to
	deadEpochs    []int64       // epochs given back; they never lock again
	hostBusy      int           // host handlers running
	host          *hostConn
	events        []proto.BrowserEvent // while no host is connected
	watch         watchState
	console       consoleState // the watched tab's console
	dialogs       map[string]dialog
	dialogSeq     int
	prompts       promptState // file choosers and sign-in requests
	uploads       *uploads    // staged copies of chosen files
	downloads     []proto.BrowserDownload
	files         map[string]string // download id -> suggested name
	eventsLost    int64             // browserEvents over HeldEvents while no host was connected
	run           RunHooks
	restored      bool // a profile restore was taken
	// unrestored: Chromium started without the stored profile, so a save
	// would replace it with a new one; it is refused.
	unrestored bool
	// off: the host could not set up the run's sign-ins, so Chromium never
	// starts in this run.
	off       bool
	ready     chan struct{} // closed when agents may start Chromium
	readyOnce sync.Once
	focus     focusState
	// focusProbeMu serialises focus probes (DOM.getDocument renumbers a
	// session's nodes); it is not b.mu, so a probe never holds b.mu while
	// it waits on Chromium.
	focusProbeMu sync.Mutex
	// setup is what the agent set up in its pages that the person's lock
	// must take the power from.
	setup agentSetup
	// decisionMu orders the writes of the decision file.
	decisionMu sync.Mutex
}

// New returns a Browser; Chromium starts on first use.
func New(cfg Config) *Browser {
	if cfg.Launch == nil {
		cfg.Launch = LaunchChromium
		if cfg.DecisionFile == "" {
			cfg.DecisionFile = DecisionFile
		}
	}
	clock := cfg.Clock
	if clock == nil {
		clock = realClock{}
	}
	if cfg.ProfileDir == "" {
		cfg.ProfileDir = ProfileDir
	}
	if cfg.DownloadDir == "" {
		cfg.DownloadDir = DownloadDir
	}
	if cfg.UploadDir == "" {
		cfg.UploadDir = UploadDir
	}
	if cfg.UploadOwner == nil {
		cfg.UploadOwner = uploadOwner
	}
	if cfg.ProfileOwner == nil {
		cfg.ProfileOwner = profileOwner
	}
	if cfg.CloseWait <= 0 {
		cfg.CloseWait = CloseWait
	}
	b := &Browser{
		cfg: cfg, clock: clock,
		pending: map[int64]*pending{}, sessions: map[string]*session{},
		attaching: map[string][]attachWait{}, own: map[string]string{},
		parked:  map[string]parkedAttach{},
		clients: map[*client]bool{}, closing: map[string]bool{},
		dialogs: map[string]dialog{}, files: map[string]string{},
		ready:   make(chan struct{}),
		uploads: newUploads(cfg.UploadDir, cfg.UploadOwner),
	}
	b.loadDecision()
	return b
}

func (b *Browser) logf(format string, args ...any) {
	if b.cfg.Logf != nil {
		b.cfg.Logf("browser: "+format, args...)
	}
}

// Start starts Chromium unless it runs, and sets the download path and the
// permissions once per browser.
func (b *Browser) Start(ctx context.Context) error {
	b.startMu.Lock()
	defer b.startMu.Unlock()
	b.mu.Lock()
	ended, running, off := b.ended, b.running, b.off
	b.mu.Unlock()
	switch {
	case ended:
		return errEnded
	case off:
		return errOff
	case running:
		return nil
	}
	b.mu.Lock()
	page := b.startPage
	b.mu.Unlock()
	p, err := b.cfg.Launch(WithStartPage(ctx, page))
	if err != nil {
		return err
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.ended {
		p.Stop()
		return errEnded
	}
	b.gen++
	b.running, b.pipe, b.out = true, p, newOutQueue()
	b.exited = make(chan struct{})
	go b.out.drain(p.In)
	go b.readPipe(b.gen, p.Out, b.exited)
	b.setupLocked()
	b.logf("chromium started")
	return nil
}

// deniedPermissions are the denied permissions as Browser.setPermission names
// them. The rule names the PermissionType values, which
// Browser.setPermission does not take; these are the descriptors of the
// same permissions (videoCapture is camera, audioCapture is microphone,
// clipboardReadWrite is clipboard-read and clipboard-write, midiSysex is
// midi with sysex).
var deniedPermissions = []map[string]any{
	{"name": "geolocation"},
	{"name": "notifications"},
	{"name": "camera"},
	{"name": "microphone"},
	{"name": "clipboard-read"},
	{"name": "clipboard-write"},
	{"name": "midi", "sysex": true},
}

func (b *Browser) setupLocked() {
	logErr := func(what string) func(json.RawMessage, *CDPError) {
		return func(_ json.RawMessage, err *CDPError) {
			if err != nil {
				b.logf("%s: %v", what, err)
			}
		}
	}
	b.callLocked("Target.setDiscoverTargets", map[string]any{"discover": true}, "", logErr("discover targets"))
	b.policyLocked()
}

// policyLocked sets the download path and denies the permissions
// It runs at start and again when an agent leaves.
func (b *Browser) policyLocked() {
	logErr := func(what string) func(json.RawMessage, *CDPError) {
		return func(_ json.RawMessage, err *CDPError) {
			if err != nil {
				b.logf("%s: %v", what, err)
			}
		}
	}
	b.callLocked("Browser.setDownloadBehavior", map[string]any{
		"behavior": "allowAndName", "downloadPath": b.cfg.DownloadDir, "eventsEnabled": true,
	}, "", logErr("download path"))
	for _, p := range deniedPermissions {
		b.callLocked("Browser.setPermission", map[string]any{"permission": p, "setting": "denied"}, "",
			logErr(fmt.Sprintf("deny %v", p["name"])))
	}
}

// Stop ends the browser for good: Chromium stops, every agent connection
// and the host connection close. Later uses are refused.
func (b *Browser) Stop() {
	b.mu.Lock()
	b.ended = true
	b.mu.Unlock()
	b.shutdown()
	b.mu.Lock()
	b.resetLocked() // agents that waited for a start close too
	host := b.host
	b.host = nil
	b.mu.Unlock()
	if host != nil {
		host.close()
	}
}

// shutdown ends Chromium so that what it holds in memory reaches the
// profile: Browser.close first, which writes the cookie store,
// then, if Chromium has not ended within CloseWait, Pipe.Stop (SIGTERM,
// then SIGKILL). Every agent connection closes. The pipe is kept, so a
// later shutdown stops it again (Pipe.Stop is safe twice).
func (b *Browser) shutdown() {
	b.mu.Lock()
	p, exited, gen, running := b.pipe, b.exited, b.gen, b.running
	// No agent command after the decision to close: what is saved is the
	// state of that moment.
	b.closingAgents++
	for c := range b.clients {
		c.close()
	}
	if running {
		b.callLocked("Browser.close", map[string]any{}, "", nil)
	}
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		b.closingAgents--
		b.mu.Unlock()
	}()
	if running && exited != nil {
		t := time.NewTimer(b.cfg.CloseWait)
		select {
		case <-exited:
		case <-t.C:
			b.logf("chromium did not close in %s; stopping it", b.cfg.CloseWait)
		}
		t.Stop()
	}
	b.mu.Lock()
	if b.gen == gen && b.running {
		b.resetLocked()
	}
	b.mu.Unlock()
	if p != nil {
		p.Stop()
	}
}

// resetLocked forgets Chromium's state and closes every agent connection.
func (b *Browser) resetLocked() {
	b.running = false
	if b.out != nil {
		b.out.close()
	}
	for id, p := range b.pending {
		if p.done != nil {
			p.done(nil, &CDPError{Code: -32000, Message: "the browser stopped"})
		}
		delete(b.pending, id)
	}
	for c := range b.clients {
		c.close()
	}
	b.clients = map[*client]bool{}
	b.sessions = map[string]*session{}
	b.attaching = map[string][]attachWait{}
	b.parked = map[string]parkedAttach{}
	b.own = map[string]string{}
	b.closing = map[string]bool{}
	b.dialogs = map[string]dialog{}
	b.prompts = promptState{seq: b.prompts.seq}
	b.uploads.dropAll()
	// The person's lock outlives a Chromium restart: the agent's new
	// connections wait as the old ones did.
	b.dropHeldLocked(nil)
	b.setup.reset()
	b.tabs = tabList{}
	b.agentTab = ""
	b.watch = watchState{}
	b.sendTabsLocked()
}

// callLocked sends one of the proxy's own commands. done, when not nil,
// runs with b.mu held when the answer comes. b.mu is held.
func (b *Browser) callLocked(method string, params any, sid string, done func(json.RawMessage, *CDPError)) {
	if !b.running {
		if done != nil {
			done(nil, &CDPError{Code: -32000, Message: errNotRunning.Error()})
		}
		return
	}
	raw, err := json.Marshal(params)
	if err != nil {
		raw = []byte("{}")
	}
	b.nextID++
	b.pending[b.nextID] = &pending{method: method, params: raw, done: done}
	b.out.push(mustJSON(command{ID: b.nextID, Method: method, Params: raw, SessionID: sid}))
}

// call is callLocked that waits for the answer. b.mu must not be held.
func (b *Browser) call(ctx context.Context, method string, params any, sid string) (json.RawMessage, error) {
	type answer struct {
		r   json.RawMessage
		err *CDPError
	}
	ch := make(chan answer, 1)
	b.mu.Lock()
	b.callLocked(method, params, sid, func(r json.RawMessage, err *CDPError) { ch <- answer{r, err} })
	b.mu.Unlock()
	select {
	case a := <-ch:
		if a.err != nil {
			return nil, a.err
		}
		return a.r, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func mustJSON(v any) []byte {
	out, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return out
}

// forwardLocked sends an agent's command to Chromium under a new id. b.mu
// is held.
func (b *Browser) forwardLocked(c *client, m agentMessage) {
	if !b.running {
		c.reply(m.id, nil, &CDPError{Code: -32000, Message: errNotRunning.Error()})
		return
	}
	b.nextID++
	if m.method == "Page.removeScriptToEvaluateOnNewDocument" {
		var ok bool
		if m, ok = b.removeScriptLocked(c, m); !ok {
			return
		}
	}
	b.fetchAnsweredLocked(m)
	p := &pending{c: c, origID: m.id, method: m.method, params: m.params, sid: m.sessionID}
	b.pending[b.nextID] = p
	if m.method == "Target.attachToTarget" {
		if t := stringParam(m.params, "targetId"); t != "" {
			b.attaching[t] = append(b.attaching[t], attachWait{p: p})
		}
	}
	if m.method == "Target.setAutoAttach" && m.sessionID == "" {
		// Chromium has one switch for the browser session: it gets on when
		// any client wants it, and the flag is read as Chromium reads it,
		// with exact keys.
		ps := exactParams(m.params)
		want := string(ps["autoAttach"]) == "true"
		p.autoWant, p.autoPrev = &want, c.autoAttach
		if want {
			// Chromium sends the attach events of the targets that exist
			// before its answer: they must find the client on (seen in a VM).
			c.autoAttach = true
		}
		if ps != nil && !want && b.anyAutoAttachLocked(c) {
			ps["autoAttach"] = json.RawMessage("true")
			if raw, err := json.Marshal(ps); err == nil {
				m.params, p.params = raw, raw
			}
		}
	}
	b.agentStepLocked(m)
	b.out.push(mustJSON(command{ID: b.nextID, Method: m.method, Params: m.params, SessionID: m.sessionID}))
}

func stringParam(params json.RawMessage, key string) string {
	var p map[string]json.RawMessage
	if json.Unmarshal(params, &p) != nil {
		return ""
	}
	var s string
	if json.Unmarshal(p[key], &s) != nil {
		return ""
	}
	return s
}

// readPipe reads Chromium's NUL-separated messages until the pipe ends.
func (b *Browser) readPipe(gen int, r io.Reader, exited chan struct{}) {
	defer close(exited)
	s := bufio.NewScanner(r)
	s.Buffer(make([]byte, 64<<10), PipeMessageBytes)
	s.Split(func(data []byte, atEOF bool) (int, []byte, error) {
		if i := bytes.IndexByte(data, 0); i >= 0 {
			return i + 1, data[:i], nil
		}
		if atEOF && len(data) > 0 {
			return 0, nil, io.ErrUnexpectedEOF
		}
		return 0, nil, nil
	})
	for s.Scan() {
		b.fromPipe(gen, bytes.Clone(s.Bytes()))
	}
	if err := s.Err(); err != nil {
		b.logf("pipe: %v", err)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if gen != b.gen || !b.running {
		return
	}
	b.logf("chromium stopped")
	p := b.pipe
	b.resetLocked()
	go p.Stop()
}

// fromPipe handles one message from Chromium.
func (b *Browser) fromPipe(gen int, raw []byte) {
	var m pipeMessage
	if err := json.Unmarshal(raw, &m); err != nil {
		b.logf("pipe: a message that is not JSON")
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if gen != b.gen || !b.running {
		return
	}
	if m.ID != nil {
		b.answerLocked(m)
		return
	}
	b.eventLocked(m, raw)
}

// answerLocked gives an answer to the client that asked, under its own id.
func (b *Browser) answerLocked(m pipeMessage) {
	p := b.pending[*m.ID]
	if p == nil {
		return
	}
	delete(b.pending, *m.ID)
	if p.method == "Target.attachToTarget" {
		b.attachAnswerLocked(p, m)
	}
	if p.c == nil {
		if p.done != nil {
			p.done(m.Result, m.Error)
		}
		return
	}
	if p.autoWant != nil {
		if m.Error == nil {
			p.c.autoAttach = *p.autoWant
		} else {
			p.c.autoAttach = p.autoPrev
		}
	}
	if m.Error == nil && p.method == "Page.addScriptToEvaluateOnNewDocument" {
		if err := b.scriptAddedLocked(p, m.Result); err != nil {
			p.c.reply(p.origID, nil, err)
			return
		}
	}
	if m.Error == nil && p.method == "Target.createTarget" {
		if t := stringParam(m.Result, "targetId"); t != "" {
			b.agentTab = t
			b.sendTabsLocked()
		}
	}
	p.c.reply(p.origID, m.Result, m.Error)
	if strings.HasPrefix(p.method, "Input.") && focusInput(stringParam(p.params, "type")) {
		b.scheduleFocusLocked()
	}
}

// attachAnswerLocked makes the session of an attach answer belong to the
// caller alone: the answer, not the event, is authoritative.
func (b *Browser) attachAnswerLocked(p *pending, m pipeMessage) {
	t := stringParam(p.params, "targetId")
	waits := b.attaching[t]
	for i, w := range waits {
		if w.p == p {
			b.attaching[t] = append(waits[:i], waits[i+1:]...)
			break
		}
	}
	if len(b.attaching[t]) == 0 {
		delete(b.attaching, t)
	}
	defer b.flushParkedLocked(t)
	sid := stringParam(m.Result, "sessionId")
	if m.Error != nil || sid == "" {
		return
	}
	s := &session{target: t, owners: map[*client]bool{}}
	if p.c == nil {
		s.own = true
		// Only the current own session intercepts file choosers and
		// sign-in requests: an older one would hold them unseen.
		if old := b.own[t]; old != "" && old != sid {
			b.disablePromptsLocked(old)
		}
		b.own[t] = sid
		b.enablePromptsLocked(sid)
	} else {
		s.owners[p.c] = true
	}
	b.sessions[sid] = s
	// The event of this attach came first and was parked: it goes to the
	// caller, before the answer.
	if pk, ok := b.parked[sid]; ok {
		delete(b.parked, sid)
		if p.c != nil {
			p.c.send(pk.raw)
		}
	}
}

// flushParkedLocked: once no explicit attach to t waits, the events parked
// for t are auto-attaches.
func (b *Browser) flushParkedLocked(t string) {
	if len(b.attaching[t]) > 0 {
		return
	}
	for sid, pk := range b.parked {
		if pk.target == t {
			delete(b.parked, sid)
			b.autoAttachedLocked(sid, pk.target, pk.typ, pk.raw)
		}
	}
}

// eventLocked routes an event: by session to the session's owners, target
// events to the clients that discover targets, the proxy's own events to
// the proxy.
func (b *Browser) eventLocked(m pipeMessage, raw []byte) {
	if m.SessionID != "" {
		s := b.sessions[m.SessionID]
		if s == nil {
			return
		}
		switch m.Method {
		case "Target.attachedToTarget":
			child := stringParam(m.Params, "sessionId")
			if child != "" {
				cs := &session{target: s.target, own: s.own, owners: copyOwners(s.owners)}
				if s.own {
					// the proxy's own session on a frame of a
					// watched page; frames inside it are attached too.
					var p struct {
						TargetInfo struct {
							TargetID string `json:"targetId"`
							Type     string `json:"type"`
						} `json:"targetInfo"`
					}
					if json.Unmarshal(m.Params, &p) == nil && p.TargetInfo.Type == "iframe" {
						cs.frame = p.TargetInfo.TargetID
						b.callLocked("Target.setAutoAttach", ownAutoAttach, child, nil)
					}
				}
				b.sessions[child] = cs
			}
		case "Target.detachedFromTarget":
			child := stringParam(m.Params, "sessionId")
			delete(b.sessions, child)
			b.setup.forget(child)
		}
		if s.own {
			b.ownEventLocked(m, s)
		} else if b.agentEventLocked(m, s, raw) {
			return
		}
		for c := range s.owners {
			c.send(raw)
		}
		return
	}
	switch m.Method {
	case "Target.targetCreated", "Target.targetInfoChanged", "Target.targetDestroyed", "Target.targetCrashed":
		b.targetEventLocked(m)
		for c := range b.clients {
			if c.discover {
				c.send(raw)
			}
		}
	case "Target.attachedToTarget":
		b.attachedLocked(m, raw)
	case "Target.detachedFromTarget":
		sid := stringParam(m.Params, "sessionId")
		if s := b.sessions[sid]; s != nil {
			for c := range s.owners {
				c.send(raw)
			}
			if s.own && b.own[s.target] == sid {
				delete(b.own, s.target)
			}
			if s.own {
				b.pagePromptsGoneLocked("", sid)
			}
			delete(b.sessions, sid)
			b.setup.forget(sid)
		}
	case "Target.receivedMessageFromTarget":
		if s := b.sessions[stringParam(m.Params, "sessionId")]; s != nil {
			for c := range s.owners {
				c.send(raw)
			}
		}
	case "Browser.downloadWillBegin", "Browser.downloadProgress":
		b.downloadEventLocked(m)
	default:
		for c := range b.clients {
			c.send(raw)
		}
	}
}

func copyOwners(o map[*client]bool) map[*client]bool {
	out := make(map[*client]bool, len(o))
	for c := range o {
		out[c] = true
	}
	return out
}

// attachedLocked gives a browser-level attachedToTarget to the client whose
// attach to that target came first, or, for an auto-attach, to the clients
// that set auto-attach.
func (b *Browser) attachedLocked(m pipeMessage, raw []byte) {
	var p struct {
		SessionID  string `json:"sessionId"`
		TargetInfo struct {
			TargetID string `json:"targetId"`
			Type     string `json:"type"`
		} `json:"targetInfo"`
	}
	if json.Unmarshal(m.Params, &p) != nil || p.SessionID == "" {
		return
	}
	t := p.TargetInfo.TargetID
	if b.sessions[p.SessionID] != nil {
		// The answer came first and decided the owner.
		for c := range b.sessions[p.SessionID].owners {
			c.send(raw)
		}
		return
	}
	if len(b.attaching[t]) > 0 {
		// An explicit attach to t waits; its answer names its session. Until then the event is nobody's.
		b.parked[p.SessionID] = parkedAttach{target: t, typ: p.TargetInfo.Type, raw: raw}
		return
	}
	b.autoAttachedLocked(p.SessionID, t, p.TargetInfo.Type, raw)
}

// autoAttachedLocked gives a session that no explicit attach claimed to the
// clients with auto-attach on. A session nobody wants, or one on the browser
// target (a second browser session, like Target.attachToBrowserTarget), is detached; it was never the proxy's.
func (b *Browser) autoAttachedLocked(sid, t, typ string, raw []byte) {
	s := &session{target: t, owners: map[*client]bool{}}
	if typ != "browser" {
		for c := range b.clients {
			if c.autoAttach {
				s.owners[c] = true
			}
		}
	}
	if len(s.owners) == 0 {
		b.callLocked("Target.detachFromTarget", map[string]any{"sessionId": sid}, "", nil)
		return
	}
	b.sessions[sid] = s
	for c := range s.owners {
		c.send(raw)
	}
}

// outQueue is the queue of messages to Chromium. The proxy's own messages
// never wait; an agent waits while PipeBacklogBytes are queued.
type outQueue struct {
	mu     sync.Mutex
	cond   *sync.Cond
	q      [][]byte
	bytes  int
	closed bool
}

func newOutQueue() *outQueue {
	q := &outQueue{}
	q.cond = sync.NewCond(&q.mu)
	return q
}

func (q *outQueue) push(m []byte) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.closed {
		return
	}
	q.q = append(q.q, append(m, 0))
	q.bytes += len(m) + 1
	q.cond.Broadcast()
}

// waitRoom waits until the backlog is below PipeBacklogBytes.
func (q *outQueue) waitRoom() {
	q.mu.Lock()
	defer q.mu.Unlock()
	for !q.closed && q.bytes > PipeBacklogBytes {
		q.cond.Wait()
	}
}

func (q *outQueue) close() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.closed = true
	q.cond.Broadcast()
}

func (q *outQueue) drain(w io.Writer) {
	for {
		q.mu.Lock()
		for !q.closed && len(q.q) == 0 {
			q.cond.Wait()
		}
		if q.closed {
			q.mu.Unlock()
			return
		}
		m := q.q[0]
		q.q = q.q[1:]
		q.bytes -= len(m)
		q.cond.Broadcast()
		q.mu.Unlock()
		if _, err := w.Write(m); err != nil {
			q.close()
			return
		}
	}
}

// parseID reads a JSON integer id.
func parseID(raw json.RawMessage) (int64, bool) {
	n, err := strconv.ParseInt(string(raw), 10, 64)
	return n, err == nil && n >= 0 && n <= proto.MaxSafeInteger
}
