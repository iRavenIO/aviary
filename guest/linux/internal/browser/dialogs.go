package browser

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// File choosers, HTTP sign-in requests and the copied selection.
//
// The proxy's own session on every page intercepts file choosers
// (Page.setInterceptFileChooserDialog) and HTTP sign-in requests (Fetch.enable
// with handleAuthRequests and no request pattern, so nothing else pauses).
// Each one goes to the host. The first answer wins, from the person or the
// agent; the other side gets "already answered".

const (
	// PromptsOpenMax is how many file choosers and sign-in requests may wait
	// for an answer at once; past it the oldest goes. 64.
	PromptsOpenMax = 64
	// PromptsPerTarget is how many may wait in one page; past it the page's
	// oldest goes. 8.
	PromptsPerTarget = 8
	// AnsweredKept is how many answered ids the proxy remembers, so a late
	// answer gets "already answered". 256.
	AnsweredKept = 256
)

var (
	errAlreadyAnswered = errors.New("already answered")
	cdpAlreadyAnswered = &CDPError{Code: -32000, Message: "already answered"}
	// cdpNeedsBackendNode refuses the agent's DOM.setFileInputFiles by
	// nodeId or objectId on a page with a chooser open or answered by the
	// person; DOM.describeNode gives the backendNodeId.
	cdpNeedsBackendNode = &CDPError{Code: -32000, Message: "a file chooser waits on this page: name the input by backendNodeId"}
)

// selectionWorld is the isolated world the selection is read in: the
// page's scripts cannot change what it calls.
const selectionWorld = "aviary-selection"

// selectionScript reads the page's selection and changes nothing.
const selectionScript = `(() => { const s = window.getSelection(); return s === null ? "" : s.toString(); })()`

// chooser is a file chooser open in a page.
type chooser struct {
	seq      int
	session  string
	target   string
	node     int64
	multiple bool
	accept   string
}

// authRequest is an HTTP sign-in request that waits in a page.
type authRequest struct {
	seq       int
	session   string
	target    string
	requestID string
}

// keptSet is a set that forgets its oldest key past AnsweredKept (a flood drops the oldest only).
type keptSet struct {
	m     map[string]bool
	order []string
}

func (k *keptSet) add(key string) {
	if k.m == nil {
		k.m = map[string]bool{}
	}
	if k.m[key] {
		return
	}
	k.m[key] = true
	k.order = append(k.order, key)
	if len(k.order) > AnsweredKept {
		delete(k.m, k.order[0])
		k.order = k.order[1:]
	}
}

func (k *keptSet) has(key string) bool { return k.m[key] }

func (k *keptSet) remove(match func(string) bool) {
	for key := range k.m {
		if match(key) {
			delete(k.m, key)
		}
	}
	k.order = slices.DeleteFunc(k.order, match)
}

// promptState holds the open file choosers and sign-in requests and what
// was answered.
type promptState struct {
	seq      int
	choosers map[string]chooser
	auths    map[string]authRequest
	answered map[string]string // id -> "agent" or "person"
	order    []string          // answered ids, oldest first
	// personNodes are the file inputs (target and node) whose chooser the
	// person answered; the agent's DOM.setFileInputFiles on one is refused
	// until a new chooser opens on it.
	personNodes keptSet
	// personAuth are the request ids of sign-in requests the person
	// answered.
	personAuth keptSet
	// personDialog are the pages whose last JavaScript dialog the person
	// answered.
	personDialog keptSet
}

func (p *promptState) init() {
	if p.choosers == nil {
		*p = promptState{seq: p.seq, choosers: map[string]chooser{}, auths: map[string]authRequest{},
			answered: map[string]string{}}
	}
}

func (p *promptState) open() int { return len(p.choosers) + len(p.auths) }

// markAnswered records who answered id, forgetting the oldest record past
// AnsweredKept.
func (p *promptState) markAnswered(id, by string) {
	p.init()
	if _, ok := p.answered[id]; ok {
		return
	}
	p.answered[id] = by
	p.order = append(p.order, id)
	if len(p.order) > AnsweredKept {
		delete(p.answered, p.order[0])
		p.order = p.order[1:]
	}
}

// unknownErr is the error of an answer to an id that is not open.
func (p *promptState) unknownErr(id, what string) error {
	if _, ok := p.answered[id]; ok {
		return errAlreadyAnswered
	}
	return fmt.Errorf("no open %s with that id", what)
}

func nodeKey(target string, node int64) string { return fmt.Sprintf("%s/%d", target, node) }

// roomLocked makes room for one more prompt on target: past
// PromptsPerTarget the page's oldest goes, past PromptsOpenMax the oldest
// of all. b.mu is held.
func (b *Browser) roomLocked(target string) {
	for {
		inPage, oldID, oldPage, oldAll, oldSeqAll, oldSeqPage := 0, "", "", "", 0, 0
		consider := func(id, t string, seq int) {
			if oldAll == "" || seq < oldSeqAll {
				oldAll, oldSeqAll = id, seq
			}
			if t == target {
				inPage++
				if oldPage == "" || seq < oldSeqPage {
					oldPage, oldSeqPage = id, seq
				}
			}
		}
		for id, c := range b.prompts.choosers {
			consider(id, c.target, c.seq)
		}
		for id, a := range b.prompts.auths {
			consider(id, a.target, a.seq)
		}
		switch {
		case inPage >= PromptsPerTarget:
			oldID = oldPage
		case b.prompts.open() >= PromptsOpenMax:
			oldID = oldAll
		default:
			return
		}
		b.closePromptLocked(oldID)
	}
}

// closePromptLocked removes an open prompt that no one answered: a sign-in
// request is canceled in Chromium. b.mu is held.
func (b *Browser) closePromptLocked(id string) {
	delete(b.prompts.choosers, id)
	if a, ok := b.prompts.auths[id]; ok {
		delete(b.prompts.auths, id)
		b.callLocked("Fetch.continueWithAuth", map[string]any{"requestId": a.requestID,
			"authChallengeResponse": map[string]any{"response": "CancelAuth"}}, a.session, nil)
	}
}

// pagePromptsGoneLocked removes the prompts of a page that navigated or
// closed, or of a session that ended (sid not empty). b.mu is
// held.
func (b *Browser) pagePromptsGoneLocked(target, sid string) {
	b.prompts.init()
	for id, c := range b.prompts.choosers {
		if (target != "" && c.target == target) || (sid != "" && c.session == sid) {
			delete(b.prompts.choosers, id)
		}
	}
	for id, a := range b.prompts.auths {
		if (target != "" && a.target == target) || (sid != "" && a.session == sid) {
			// The request ended with the page; nothing waits in Chromium.
			delete(b.prompts.auths, id)
		}
	}
	if target != "" {
		// Node ids do not outlive a page's document.
		b.prompts.personNodes.remove(func(k string) bool { return strings.HasPrefix(k, target+"/") })
	}
}

// enablePrompts turns the interception of file choosers and sign-in
// requests on in the proxy's session sid. b.mu is held.
func (b *Browser) enablePromptsLocked(sid string) {
	logErr := func(method string) func(json.RawMessage, *CDPError) {
		return func(_ json.RawMessage, err *CDPError) {
			if err != nil {
				b.logf("%s: %v", method, err)
			}
		}
	}
	b.callLocked("Page.setInterceptFileChooserDialog", map[string]any{"enabled": true}, sid,
		logErr("Page.setInterceptFileChooserDialog"))
	// An empty pattern list pauses no request; only sign-in requests stop.
	b.callLocked("Fetch.enable", map[string]any{"patterns": []any{}, "handleAuthRequests": true}, sid,
		logErr("Fetch.enable"))
}

// disablePromptsLocked turns the interception off in an older session of
// the proxy. b.mu is held.
func (b *Browser) disablePromptsLocked(sid string) {
	b.callLocked("Page.setInterceptFileChooserDialog", map[string]any{"enabled": false}, sid, nil)
	b.callLocked("Fetch.disable", map[string]any{}, sid, nil)
}

// chooserLocked tells the host of a file chooser. b.mu is held.
func (b *Browser) chooserLocked(m pipeMessage, s *session) {
	var p struct {
		Mode          string `json:"mode"`
		BackendNodeID int64  `json:"backendNodeId"`
	}
	// A chooser with no input element (no backendNodeId)
	// cannot be given files and is not shown.
	if json.Unmarshal(m.Params, &p) != nil || p.BackendNodeID <= 0 || !validID(s.target) ||
		b.own[s.target] != m.SessionID {
		return
	}
	b.prompts.init()
	b.roomLocked(s.target)
	b.prompts.seq++
	id := fmt.Sprintf("f%d", b.prompts.seq)
	c := chooser{seq: b.prompts.seq, session: m.SessionID, target: s.target, node: p.BackendNodeID,
		multiple: p.Mode == "selectMultiple"}
	b.prompts.choosers[id] = c
	key := nodeKey(c.target, c.node)
	b.prompts.personNodes.remove(func(k string) bool { return k == key })
	// The accept attribute is read from the input; the message goes when
	// the answer comes, with or without it.
	b.callLocked("DOM.describeNode", map[string]any{"backendNodeId": p.BackendNodeID}, m.SessionID,
		func(raw json.RawMessage, _ *CDPError) {
			var d struct {
				Node struct {
					Attributes []string `json:"attributes"`
				} `json:"node"`
			}
			_ = json.Unmarshal(raw, &d)
			accept := ""
			for i := 0; i+1 < len(d.Node.Attributes); i += 2 {
				if strings.EqualFold(d.Node.Attributes[i], "accept") {
					accept = cleanText(d.Node.Attributes[i+1], proto.BrowserAcceptBytes, false)
				}
			}
			if open, ok := b.prompts.choosers[id]; ok {
				open.accept = accept
				b.prompts.choosers[id] = open
				b.announceChooserLocked(id, open)
			}
		})
}

// announceChooserLocked tells the host of an open chooser. b.mu is held.
func (b *Browser) announceChooserLocked(id string, c chooser) {
	if b.host != nil {
		b.host.queue(proto.BrowserFileChooser{Target: c.target, ID: id, Multiple: c.multiple, Accept: c.accept}, nil)
	}
}

// authLocked tells the host of an HTTP sign-in request. A proxy's request,
// one that cannot be shown, one over PromptsOpenMax and one while no host is
// connected are not held. b.mu is held.
func (b *Browser) authLocked(m pipeMessage, s *session) {
	var p struct {
		RequestID     string `json:"requestId"`
		AuthChallenge struct {
			Source string `json:"source"`
			Origin string `json:"origin"`
			Scheme string `json:"scheme"`
			Realm  string `json:"realm"`
		} `json:"authChallenge"`
	}
	if json.Unmarshal(m.Params, &p) != nil || p.RequestID == "" {
		return
	}
	answer := func(response string) {
		b.callLocked("Fetch.continueWithAuth", map[string]any{"requestId": p.RequestID,
			"authChallengeResponse": map[string]any{"response": response}}, m.SessionID, nil)
	}
	if p.AuthChallenge.Source == "Proxy" {
		// A proxy's challenge is Chromium's to handle, as
		// before the interception.
		answer("Default")
		return
	}
	b.prompts.init()
	a := proto.BrowserAuth{Target: s.target, Host: originHost(p.AuthChallenge.Origin),
		Realm:  cleanText(p.AuthChallenge.Realm, proto.BrowserRealmBytes, false),
		Scheme: strings.ToLower(p.AuthChallenge.Scheme)}
	b.prompts.seq++
	a.ID = fmt.Sprintf("a%d", b.prompts.seq)
	if b.own[s.target] != m.SessionID {
		// An older session of the proxy, turned off: Chromium's own way.
		answer("Default")
		return
	}
	if b.host == nil || a.Validate() != nil {
		answer("CancelAuth")
		return
	}
	b.roomLocked(s.target)
	b.prompts.auths[a.ID] = authRequest{seq: b.prompts.seq, session: m.SessionID, target: s.target, requestID: p.RequestID}
	b.host.queue(a, nil)
}

// originHost is the host name of an origin, empty when there is none.
func originHost(origin string) string {
	u, err := url.Parse(origin)
	if err != nil {
		return ""
	}
	return u.Hostname()
}

// answerChooser gives the chooser the person's files, or cancels it. Every
// path must lie inside the run's project folder or the download folder and
// is opened there without following a link; Chromium gets staged copies. A refused answer leaves the chooser open and tells the host
// of it again, so the person can answer again.
func (b *Browser) answerChooser(m proto.BrowserFileChooserAnswer) error {
	b.mu.Lock()
	b.prompts.init()
	c, ok := b.prompts.choosers[m.ID]
	if !ok {
		err := b.prompts.unknownErr(m.ID, "file chooser")
		b.mu.Unlock()
		return err
	}
	b.mu.Unlock()
	var staged, dirs []string
	if !m.Cancel {
		var err error
		if !c.multiple && len(m.Paths) > 1 {
			err = errors.New("the file chooser takes one file")
		} else {
			staged, dirs, err = b.uploads.stageWithin(m.Paths, b.chosenFile())
		}
		if err != nil {
			b.mu.Lock()
			if open, ok := b.prompts.choosers[m.ID]; ok {
				b.announceChooserLocked(m.ID, open)
			}
			b.mu.Unlock()
			return err
		}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if _, ok := b.prompts.choosers[m.ID]; !ok {
		b.uploads.drop(dirs)
		return b.prompts.unknownErr(m.ID, "file chooser")
	}
	delete(b.prompts.choosers, m.ID)
	b.prompts.markAnswered(m.ID, "person")
	if m.Cancel {
		return nil
	}
	b.prompts.personNodes.add(nodeKey(c.target, c.node))
	b.uploads.keep(c.target, c.node, dirs)
	b.callLocked("DOM.setFileInputFiles", map[string]any{"files": staged, "backendNodeId": c.node}, c.session,
		func(_ json.RawMessage, err *CDPError) {
			if err != nil {
				b.logf("DOM.setFileInputFiles: code %d", err.Code)
			}
		})
	return nil
}

// chosenFile is where chosen files may come from and who may own them: the
// run's project folder (the agent user) and the download folder (the agent
// user or Chromium's user browser).
func (b *Browser) chosenFile() chosenFile {
	b.mu.Lock()
	project := b.run.Project
	b.mu.Unlock()
	// Without the run's project folder only Chromium's files pass.
	c := chosenFile{roots: []string{b.cfg.DownloadDir}, owners: []int{BrowserUID}}
	if project != nil {
		if dir, uid, _, ok := project(); ok {
			c.roots = append(c.roots, dir)
			c.owners = []int{uid, BrowserUID}
			if uid < 0 {
				c.owners = nil // tests: no owner check
			}
		}
	}
	return c
}

// stageAgentFiles checks and stages the files of the agent's
// DOM.setFileInputFiles like the person's and points the command
// at the copies. It returns false when it replied to the agent itself.
func (b *Browser) stageAgentFiles(c *client, m *agentMessage) bool {
	p := exactParams(m.params)
	var files []string
	if p == nil || json.Unmarshal(p["files"], &files) != nil {
		c.reply(m.id, nil, &CDPError{Code: -32602, Message: "files must be a list of paths"})
		return false
	}
	if len(files) == 0 {
		return true
	}
	chosen := b.chosenFile()
	chosen.agent = true
	staged, dirs, err := b.uploads.stageWithin(files, chosen)
	if err != nil {
		c.reply(m.id, nil, &CDPError{Code: -32000, Message: "the files must be regular files in the project folder or the download folder"})
		return false
	}
	p["files"] = mustJSON(staged)
	m.params = mustJSON(p)
	m.staged = dirs
	b.mu.Lock()
	s := b.sessions[m.sessionID]
	if s != nil {
		b.uploads.keep(s.target, 0, dirs)
	}
	b.mu.Unlock()
	if s == nil {
		b.uploads.drop(dirs)
	}
	return true
}

// answerAuth answers a sign-in request for the person.
func (b *Browser) answerAuth(m proto.BrowserAuthAnswer) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.prompts.init()
	a, ok := b.prompts.auths[m.ID]
	if !ok {
		return b.prompts.unknownErr(m.ID, "sign-in request")
	}
	delete(b.prompts.auths, m.ID)
	b.prompts.markAnswered(m.ID, "person")
	b.prompts.personAuth.add(a.requestID)
	r := map[string]any{"response": "CancelAuth"}
	if !m.Cancel {
		r = map[string]any{"response": "ProvideCredentials", "username": m.User, "password": m.Password}
	}
	b.callLocked("Fetch.continueWithAuth", map[string]any{"requestId": a.requestID, "authChallengeResponse": r},
		a.session, func(_ json.RawMessage, err *CDPError) {
			if err != nil {
				// The error names the method only: never the user or password.
				b.logf("Fetch.continueWithAuth: code %d", err.Code)
			}
		})
	return nil
}

// copySelectionLocked reads the selection of a page in an isolated world,
// so the page's scripts cannot change what it calls, and sends
// it to the host, cut to BrowserSelectionBytes on a character boundary.
// b.mu is held.
func (b *Browser) copySelectionLocked(target, sid string) {
	failed := func() { b.logf("copySelection: the selection could not be read") }
	b.callLocked("Page.createIsolatedWorld", map[string]any{"frameId": target, "worldName": selectionWorld,
		"grantUniveralAccess": false}, sid, func(raw json.RawMessage, err *CDPError) {
		var w struct {
			ExecutionContextID int64 `json:"executionContextId"`
		}
		if err != nil || json.Unmarshal(raw, &w) != nil || w.ExecutionContextID == 0 {
			failed()
			return
		}
		b.callLocked("Runtime.evaluate", map[string]any{
			"expression": selectionScript, "contextId": w.ExecutionContextID, "returnByValue": true,
			"silent": true, "userGesture": false, "awaitPromise": false,
		}, sid, func(raw json.RawMessage, err *CDPError) {
			var r struct {
				Result struct {
					Value any `json:"value"`
				} `json:"result"`
				ExceptionDetails json.RawMessage `json:"exceptionDetails"`
			}
			if err != nil || json.Unmarshal(raw, &r) != nil || r.ExceptionDetails != nil {
				failed()
				return
			}
			text, _ := r.Result.Value.(string)
			if b.host != nil {
				b.host.queue(proto.BrowserSelection{Target: target, Text: selectionText(text)}, nil)
			}
		})
	})
}

// selectionText keeps what a selection message may hold, at most
// BrowserSelectionBytes.
func selectionText(s string) string { return cleanText(s, proto.BrowserSelectionBytes, true) }

// dialogClosedLocked records the dialogs of a session that closed without
// the person's answer: the agent (or the page) answered them. b.mu is held.
func (b *Browser) dialogClosedLocked(sid string) {
	for id, d := range b.dialogs {
		if d.session == sid {
			delete(b.dialogs, id)
			b.prompts.markAnswered(id, "agent")
		}
	}
}

// agentPromptLocked handles an agent command that answers a chooser, a
// sign-in request or a dialog, when it is about to reach Chromium (after
// the lock). It returns true when it replied to the agent itself.
// b.mu is held.
func (b *Browser) agentPromptLocked(c *client, m agentMessage) bool {
	s := b.sessions[m.sessionID]
	if m.sessionID == "" || s == nil {
		return false
	}
	b.prompts.init()
	p := exactParams(m.params)
	switch m.method {
	case "DOM.setFileInputFiles":
		var node int64
		if _, ok := p["backendNodeId"]; !ok {
			// nodeId or objectId: the input cannot be told apart, so it is
			// refused while the page has a chooser open or answered by the
			// person. The page's own script can still clear the
			// input; that is the limit of "first answer wins".
			if b.pagePromptLocked(s.target) {
				b.uploads.drop(m.staged)
				c.reply(m.id, nil, cdpNeedsBackendNode)
				return true
			}
			return false
		}
		if json.Unmarshal(p["backendNodeId"], &node) != nil || node <= 0 {
			return false
		}
		if b.prompts.personNodes.has(nodeKey(s.target, node)) {
			b.uploads.drop(m.staged)
			c.reply(m.id, nil, cdpAlreadyAnswered)
			return true
		}
		for id, ch := range b.prompts.choosers {
			if ch.target == s.target && ch.node == node {
				delete(b.prompts.choosers, id)
				b.prompts.markAnswered(id, "agent")
			}
		}
		b.uploads.keep(s.target, node, m.staged)
	case "Fetch.continueWithAuth":
		var rid string
		if json.Unmarshal(p["requestId"], &rid) != nil {
			return false
		}
		if b.prompts.personAuth.has(rid) {
			c.reply(m.id, nil, cdpAlreadyAnswered)
			return true
		}
		for id, a := range b.prompts.auths {
			if a.requestID != rid {
				continue
			}
			// The request waits in the proxy's session: the proxy answers
			// it with the agent's fields only.
			var r struct {
				Response string `json:"response"`
				Username string `json:"username"`
				Password string `json:"password"`
			}
			_ = json.Unmarshal(p["authChallengeResponse"], &r)
			out := map[string]any{"response": r.Response}
			if r.Response == "ProvideCredentials" {
				out["username"], out["password"] = r.Username, r.Password
			} else if r.Response != "Default" {
				out["response"] = "CancelAuth"
			}
			delete(b.prompts.auths, id)
			b.prompts.markAnswered(id, "agent")
			b.callLocked("Fetch.continueWithAuth", map[string]any{"requestId": rid, "authChallengeResponse": out},
				a.session, nil)
			// A step with the method and page only, never the values.
			b.agentStepLocked(m)
			c.reply(m.id, json.RawMessage(`{}`), nil)
			return true
		}
	case "Page.handleJavaScriptDialog":
		for _, d := range b.dialogs {
			if d.target == s.target {
				return false
			}
		}
		if b.prompts.personDialog.has(s.target) {
			c.reply(m.id, nil, cdpAlreadyAnswered)
			return true
		}
	}
	return false
}

// pagePromptLocked reports whether target has a chooser open or a file
// input the person answered. b.mu is held.
func (b *Browser) pagePromptLocked(target string) bool {
	for _, ch := range b.prompts.choosers {
		if ch.target == target {
			return true
		}
	}
	for _, k := range b.prompts.personNodes.order {
		if strings.HasPrefix(k, target+"/") {
			return true
		}
	}
	return false
}

// chooserPath checks one path of a file chooser answer (openChosen) and
// closes the file.
func chooserPath(p string, roots []string) error {
	f, err := openChosen(p, chosenFile{roots: roots})
	if err == nil {
		_ = f.Close()
	}
	return err
}
