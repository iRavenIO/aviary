package browser

import (
	"context"
	"encoding/json"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// FocusProbeWait bounds one focus probe, so a page that hangs (a dialog, a
// busy script) never holds the probe. 2 seconds.
const FocusProbeWait = 2 * time.Second

// focusDepth is how many same-process frames and open shadow roots the
// probe follows down to the focused element. 8.
const focusDepth = 8

// The focus probe reads the DOM through the proxy's own session only
//: DOM.getDocument, DOM.querySelector(":focus"),
// DOM.describeNode. It runs no script, makes no world and hands out no
// object id, so neither the page nor the agent has anything of the proxy's
// to reach. Node ids are per session; the agent's sessions never see them.

// focusState is the focus probe's state. b.mu guards it.
type focusState struct {
	busy  bool // a probe runs
	again bool // probe once more when it ends
	sent  bool // last went to the host
	last  proto.BrowserFocus
	// The host's numbered inputs and actions. received is the highest
	// N read; pending holds the N of each input whose CDP command has not
	// answered yet. Host messages are read in order, so every N below the
	// lowest pending one was handled.
	received int64
	pending  map[int64]bool
	// The token of each field seen (key: session and
	// backend node), and the fields once seen as secret.
	tokens    map[string]string
	sticky    map[string]bool
	nextToken int64
	// the guest drops printable keys sent for dropField
	// (believed secret or not) until the host moves the focus or sends a
	// key for another field; reports say Dropped meanwhile.
	dropping   bool
	dropField  string
	dropSecret bool
	idle       chan struct{} // closed when pending empties
}

// echoLocked is the N a probe started now may echo: the highest N whose
// input, and every input before it, Chromium has answered. b.mu is held.
func (b *Browser) echoLocked() int64 {
	if len(b.focus.pending) == 0 {
		return b.focus.received
	}
	low := int64(0)
	for n := range b.focus.pending {
		if low == 0 || n < low {
			low = n
		}
	}
	return low - 1
}

// hostInputLocked records that the host's input or action n was read. b.mu
// is held.
func (b *Browser) hostInputLocked(n int64, waits bool) {
	if n <= 0 {
		return
	}
	b.focus.received = max(b.focus.received, n)
	if waits {
		if b.focus.pending == nil {
			b.focus.pending = map[int64]bool{}
		}
		b.focus.pending[n] = true
	}
}

// hostInputDoneLocked ends the wait for input n. When probe is set, the
// focus is probed after it, and the report carries the echo even when the
// focus did not change. b.mu is held.
func (b *Browser) hostInputDoneLocked(n int64, probe bool) {
	delete(b.focus.pending, n)
	if len(b.focus.pending) == 0 && b.focus.idle != nil {
		close(b.focus.idle)
		b.focus.idle = nil
	}
	if probe {
		b.scheduleFocusLocked()
	}
}

// scheduleFocusLocked probes the watched page's focus soon, after host
// input and the agent's Input.* commands. Probes never overlap: one asked
// for while another runs runs after it. b.mu is held.
func (b *Browser) scheduleFocusLocked() {
	if b.watch.session == "" || b.host == nil {
		return
	}
	if b.focus.busy {
		b.focus.again = true
		return
	}
	b.focus.busy = true
	go b.focusLoop()
}

func (b *Browser) focusLoop() {
	for {
		b.mu.Lock()
		target, sid := b.watch.target, b.watch.session
		// Taken before the probe: every input up to echo was handled
		// before the probe began.
		echo := b.echoLocked()
		b.mu.Unlock()
		f := proto.BrowserFocus{Target: target, Kind: "none"}
		if sid != "" {
			f = b.probeFocus(target, sid)
		}
		f.Echo = echo
		b.mu.Lock()
		f.Dropped = b.focus.dropping
		if sid != "" && b.watch.session == sid && b.host != nil && (!b.focus.sent || f != b.focus.last) {
			if f.Validate() == nil {
				b.focus.last, b.focus.sent = f, true
				b.host.queue(f, nil)
			}
		}
		if b.focus.again {
			b.focus.again = false
			b.mu.Unlock()
			continue
		}
		b.focus.busy = false
		b.mu.Unlock()
		return
	}
}

// domNode is what DOM.describeNode says of a node.
type domNode struct {
	NodeID          int64     `json:"nodeId"`
	BackendNodeID   int64     `json:"backendNodeId"`
	NodeType        int64     `json:"nodeType"`
	NodeValue       string    `json:"nodeValue"`
	LocalName       string    `json:"localName"`
	Attributes      []string  `json:"attributes"`
	FrameID         string    `json:"frameId"`
	Children        []domNode `json:"children"`
	ContentDocument *struct {
		BackendNodeID int64  `json:"backendNodeId"`
		DocumentURL   string `json:"documentURL"`
	} `json:"contentDocument"`
	ShadowRoots []struct {
		BackendNodeID  int64  `json:"backendNodeId"`
		ShadowRootType string `json:"shadowRootType"`
	} `json:"shadowRoots"`
}

// focusHit is where the probe found the focus: the node, the proxy's
// session it is in (an out-of-process frame has its own), the URL of its
// document, and the scope (document or shadow root) it was found in.
// opaque is "frame" or "shadow" when the focus is inside something the
// probe cannot read; the node is then the frame or the host.
type focusHit struct {
	node   domNode
	sid    string
	docURL string
	scope  int64
	opaque string
}

// focusStickyMax bounds the fields the guest remembers per watched page
// (tokens and fields once seen as secret). 4096.
const focusStickyMax = 4096

// probeFocus reads the focused element of the page target through the
// proxy's session sid. Anything that fails is kind "none". Probes never
// overlap: DOM.getDocument renumbers the session's nodes.
func (b *Browser) probeFocus(target, sid string) proto.BrowserFocus {
	b.focusProbeMu.Lock()
	defer b.focusProbeMu.Unlock()
	ctx, cancel := context.WithCancel(context.Background())
	timer := b.clock.AfterFunc(FocusProbeWait, cancel)
	defer func() {
		timer.Stop()
		cancel()
	}()
	f := proto.BrowserFocus{Target: target, Kind: "none"}
	tabHost := ""
	b.mu.Lock()
	if t := b.tabs.find(target); t != nil {
		tabHost = focusHost(t.URL)
	}
	b.mu.Unlock()
	f.Host = tabHost
	hit, ok := b.focusedNode(ctx, sid)
	if !ok {
		return f
	}
	switch {
	case hit.opaque != "":
		// A frame or shadow root the probe cannot read is
		// secret, with no site, so typing in it gets fakes no site swaps.
		f.Kind, f.Reason, f.Host = "secret", hit.opaque, ""
	default:
		f.Kind, f.Autocomplete, f.Reason = focusKind(hit.node, b.focusLabel(ctx, hit))
		if hit.docURL != "" {
			f.Host = focusHost(hit.docURL)
		} else if hit.sid != sid {
			f.Host = ""
		}
	}
	if f.Kind == "none" {
		return f
	}
	key := hit.sid + "/" + strconv.FormatInt(hit.node.BackendNodeID, 10)
	b.mu.Lock()
	defer b.mu.Unlock()
	fs := &b.focus
	if fs.tokens == nil || len(fs.tokens) >= focusStickyMax {
		fs.tokens = map[string]string{}
	}
	if fs.sticky == nil {
		fs.sticky = map[string]bool{}
	}
	tok, seen := fs.tokens[key]
	if !seen {
		fs.nextToken++
		tok = "f" + strconv.FormatInt(fs.nextToken, 10)
		fs.tokens[key] = tok
	}
	f.Field = tok
	// a field once seen as secret stays secret for the page's
	// life, whatever its attributes say later.
	switch {
	case f.Kind == "secret":
		if len(fs.sticky) < focusStickyMax {
			fs.sticky[key] = true
		}
	case fs.sticky[key]:
		f.Kind, f.Reason = "secret", "sticky"
	}
	return f
}

// focusedNode finds the focused element, following same-process frames,
// out-of-process frames through the proxy's own session on them, and shadow roots of either mode.
func (b *Browser) focusedNode(ctx context.Context, sid string) (focusHit, bool) {
	hit := focusHit{sid: sid}
	scope, docURL, ok := b.focusDocument(ctx, sid)
	if !ok {
		return hit, false
	}
	hit.docURL, hit.scope = docURL, scope
	var found domNode
	inShadow := false
	for i := 0; i < focusDepth; i++ {
		var q struct {
			NodeID int64 `json:"nodeId"`
		}
		if !b.domCall(ctx, hit.sid, "DOM.querySelector", map[string]any{"nodeId": scope, "selector": ":focus"}, &q) || q.NodeID == 0 {
			// Nothing focused below: a shadow host keeps the focus itself;
			// a frame whose document has no focused field is none.
			hit.node = found
			if inShadow && found.NodeID != 0 && closedShadow(found) {
				hit.opaque = "shadow"
				return hit, true
			}
			return hit, found.NodeID != 0 && !isFrame(found)
		}
		var d struct {
			Node domNode `json:"node"`
		}
		if !b.domCall(ctx, hit.sid, "DOM.describeNode", map[string]any{"nodeId": q.NodeID, "depth": 1, "pierce": true}, &d) {
			return hit, false
		}
		found = d.Node
		found.NodeID = q.NodeID
		hit.scope = scope
		inShadow = false
		next := int64(0)
		switch {
		case isFrame(found) && found.ContentDocument != nil:
			next = found.ContentDocument.BackendNodeID
			hit.docURL = found.ContentDocument.DocumentURL
		case isFrame(found):
			child := b.frameSession(found.FrameID)
			if child == "" {
				hit.node, hit.opaque = found, "frame"
				return hit, true
			}
			s, u, ok := b.focusDocument(ctx, child)
			if !ok {
				hit.node, hit.opaque = found, "frame"
				return hit, true
			}
			hit.sid, hit.docURL, scope = child, u, s
			found = domNode{}
			continue
		default:
			if len(found.ShadowRoots) > 0 {
				next = found.ShadowRoots[0].BackendNodeID
				inShadow = true
			}
		}
		if next == 0 {
			hit.node = found
			return hit, !isFrame(found)
		}
		var pushed struct {
			NodeIDs []int64 `json:"nodeIds"`
		}
		if !b.domCall(ctx, hit.sid, "DOM.pushNodesByBackendIdsToFrontend", map[string]any{"backendNodeIds": []int64{next}}, &pushed) ||
			len(pushed.NodeIDs) != 1 || pushed.NodeIDs[0] == 0 {
			if inShadow && closedShadow(found) {
				hit.node, hit.opaque = found, "shadow"
				return hit, true
			}
			return hit, false
		}
		scope = pushed.NodeIDs[0]
	}
	return hit, false
}

// domCall runs one DOM command on the proxy's session and decodes its
// answer into out.
func (b *Browser) domCall(ctx context.Context, sid, method string, params, out any) bool {
	raw, err := b.call(ctx, method, params, sid)
	return err == nil && json.Unmarshal(raw, out) == nil
}

func isFrame(n domNode) bool { return n.LocalName == "iframe" || n.LocalName == "frame" }

func closedShadow(n domNode) bool {
	return slices.ContainsFunc(n.ShadowRoots, func(r struct {
		BackendNodeID  int64  `json:"backendNodeId"`
		ShadowRootType string `json:"shadowRootType"`
	}) bool {
		return r.ShadowRootType == "closed"
	})
}

// focusDocument is the root node and URL of the document of session sid.
func (b *Browser) focusDocument(ctx context.Context, sid string) (int64, string, bool) {
	var doc struct {
		Root struct {
			NodeID      int64  `json:"nodeId"`
			DocumentURL string `json:"documentURL"`
		} `json:"root"`
	}
	if !b.domCall(ctx, sid, "DOM.getDocument", map[string]any{"depth": 0}, &doc) || doc.Root.NodeID == 0 {
		return 0, "", false
	}
	return doc.Root.NodeID, doc.Root.DocumentURL, true
}

// frameSession is the proxy's own session on the out-of-process frame
// frameID, or "" when there is none (yet).
func (b *Browser) frameSession(frameID string) string {
	if frameID == "" {
		return ""
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for sid, s := range b.sessions {
		if s.own && s.frame == frameID {
			return sid
		}
	}
	return ""
}

// focusLabel is the text of the label element for the field (label for=
// its id), read with DOM commands only, at most focusLabelBytes. "" when
// the id is not plain or there is no such label.
func (b *Browser) focusLabel(ctx context.Context, hit focusHit) string {
	id := attrOf(hit.node, "id")
	if id == "" || hit.scope == 0 || strings.ContainsFunc(id, func(r rune) bool {
		return r != '-' && r != '_' && (r < '0' || r > '9') && (r < 'a' || r > 'z') && (r < 'A' || r > 'Z')
	}) {
		return ""
	}
	var q struct {
		NodeID int64 `json:"nodeId"`
	}
	if !b.domCall(ctx, hit.sid, "DOM.querySelector", map[string]any{"nodeId": hit.scope, "selector": `label[for="` + id + `"]`}, &q) || q.NodeID == 0 {
		return ""
	}
	var d struct {
		Node domNode `json:"node"`
	}
	if !b.domCall(ctx, hit.sid, "DOM.describeNode", map[string]any{"nodeId": q.NodeID, "depth": 3}, &d) {
		return ""
	}
	var sb strings.Builder
	var walk func(n domNode)
	walk = func(n domNode) {
		if sb.Len() >= focusLabelBytes {
			return
		}
		if n.NodeType == 3 {
			sb.WriteString(n.NodeValue)
			sb.WriteByte(' ')
		}
		for _, c := range n.Children {
			walk(c)
		}
	}
	walk(d.Node)
	return sb.String()
}

// focusLabelBytes bounds the label text read. 256.
const focusLabelBytes = 256

func attrOf(n domNode, name string) string {
	for i := 0; i+1 < len(n.Attributes); i += 2 {
		if strings.EqualFold(n.Attributes[i], name) {
			return n.Attributes[i+1]
		}
	}
	return ""
}

// secretWords are the words of a name, id or label that make a field
// secret, matched in the letters and digits of the text,
// lower case. pin is matched as a whole word only: "shipping" holds it.
var secretWords = []string{"password", "passwd", "pwd", "cvc", "cvv", "cardnumber"}

// secretName tells whether a name, id, label, aria-label or placeholder
// names a secret.
func secretName(texts ...string) bool {
	for _, t := range texts {
		var squash strings.Builder
		for _, r := range strings.ToLower(t) {
			if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
				squash.WriteRune(r)
			}
		}
		if slices.ContainsFunc(secretWords, func(w string) bool { return strings.Contains(squash.String(), w) }) {
			return true
		}
		for _, w := range nameWords(t) {
			if w == "pin" {
				return true
			}
		}
	}
	return false
}

// nameWords splits a name into words at anything not a letter or digit and
// where lower case turns to upper case (cardPin, card_pin, card-pin).
func nameWords(t string) []string {
	var out []string
	var cur []rune
	prevLower := false
	flush := func() {
		if len(cur) > 0 {
			out = append(out, strings.ToLower(string(cur)))
			cur = cur[:0]
		}
	}
	for _, r := range t {
		alnum := r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9'
		upper := r >= 'A' && r <= 'Z'
		switch {
		case !alnum:
			flush()
		case upper && prevLower:
			flush()
			cur = append(cur, r)
		default:
			cur = append(cur, r)
		}
		prevLower = r >= 'a' && r <= 'z'
	}
	flush()
	return out
}

// focusKind is kind, autocomplete and reason of a focused element: secret
// for input[type=password], the autocomplete values current-password,
// new-password, one-time-code, cc-number, cc-csc and cc-exp*, and a name,
// id, label, aria-label or placeholder that names a password, PIN, card
// number or security code; text for other editable elements;
// none otherwise. Attributes that come in pairs only are read.
func focusKind(n domNode, label string) (kind, autocomplete, reason string) {
	if len(n.Attributes)%2 != 0 {
		return "none", "", ""
	}
	attr := map[string]string{}
	for i := 0; i < len(n.Attributes); i += 2 {
		k := strings.ToLower(n.Attributes[i])
		if _, dup := attr[k]; !dup {
			attr[k] = n.Attributes[i+1]
		}
	}
	ac := strings.ToLower(strings.TrimSpace(attr["autocomplete"]))
	secretAC := slices.ContainsFunc(strings.Fields(ac), func(t string) bool {
		// Card number, security code and expiry fields are secret too.
		return t == "current-password" || t == "new-password" || t == "one-time-code" ||
			t == "cc-number" || t == "cc-csc" || strings.HasPrefix(t, "cc-exp")
	})
	named := secretName(attr["name"], attr["id"], attr["aria-label"], attr["placeholder"], label)
	_, readOnly := attr["readonly"]
	_, disabled := attr["disabled"]
	editable := !readOnly && !disabled
	ac = cleanText(ac, proto.BrowserAutocompleteBytes, false)
	why := ""
	switch {
	case secretAC:
		why = "autocomplete"
	case named:
		why = "name"
	}
	switch strings.ToLower(n.LocalName) {
	case "input":
		typ := strings.ToLower(strings.TrimSpace(attr["type"]))
		if typ == "" {
			typ = "text"
		}
		switch {
		case typ == "password":
			return "secret", ac, "type"
		case why != "" && editable && slices.Contains([]string{"text", "email", "search", "tel", "url", "number"}, typ):
			return "secret", ac, why
		case secretAC:
			return "secret", ac, why
		case editable && slices.Contains([]string{"text", "email", "search", "tel", "url", "number"}, typ):
			return "text", ac, ""
		}
		return "none", "", ""
	case "textarea":
		if !editable {
			return "none", "", ""
		}
	default:
		ce, ok := attr["contenteditable"]
		if !ok || strings.EqualFold(strings.TrimSpace(ce), "false") {
			return "none", "", ""
		}
	}
	if why != "" {
		return "secret", ac, why
	}
	return "text", ac, ""
}

// focusHost is the host of a page's URL, or "" when it has none or is not
// plain visible ASCII.
func focusHost(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return ""
	}
	h := u.Hostname()
	if len(h) > proto.BrowserHostBytes || strings.ContainsFunc(h, func(r rune) bool { return r <= ' ' || r > '~' }) {
		return ""
	}
	return h
}

// focusInput tells whether an input event may move the focus.
func focusInput(eventType string) bool {
	return eventType != "mouseMoved" && eventType != "mouseWheel"
}
