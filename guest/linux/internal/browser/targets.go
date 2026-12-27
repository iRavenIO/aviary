package browser

import (
	"encoding/json"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// PageLimit is the most page targets of a run.
const PageLimit = 20

// target is one target Chromium told of.
type target struct {
	ID       string
	Type     string
	Title    string
	URL      string
	OpenerID string
	Loading  bool
	raw      json.RawMessage // its targetInfo, for a late discoverer
}

// tabList keeps the targets in the order they came.
type tabList struct {
	all []*target
}

func (l *tabList) find(id string) *target {
	for _, t := range l.all {
		if t.ID == id {
			return t
		}
	}
	return nil
}

func (l *tabList) remove(id string) {
	for i, t := range l.all {
		if t.ID == id {
			l.all = append(l.all[:i], l.all[i+1:]...)
			return
		}
	}
}

func (l *tabList) pages() []*target {
	var out []*target
	for _, t := range l.all {
		if t.Type == "page" {
			out = append(out, t)
		}
	}
	return out
}

// targetEventLocked keeps the target list and sends the tabs to the host.
func (b *Browser) targetEventLocked(m pipeMessage) {
	var p struct {
		TargetID   string          `json:"targetId"`
		TargetInfo json.RawMessage `json:"targetInfo"`
	}
	if json.Unmarshal(m.Params, &p) != nil {
		return
	}
	switch m.Method {
	case "Target.targetDestroyed", "Target.targetCrashed":
		b.tabs.remove(p.TargetID)
		delete(b.closing, p.TargetID)
		for id, d := range b.dialogs {
			if d.target == p.TargetID {
				delete(b.dialogs, id)
			}
		}
		b.pagePromptsGoneLocked(p.TargetID, "")
		b.uploads.dropTarget(p.TargetID)
		if b.agentTab == p.TargetID {
			b.agentTab = ""
		}
		if b.watch.target == p.TargetID {
			b.watch = watchState{}
		}
		b.sendTabsLocked()
		return
	}
	var info struct {
		TargetID string `json:"targetId"`
		Type     string `json:"type"`
		Title    string `json:"title"`
		URL      string `json:"url"`
		OpenerID string `json:"openerId"`
	}
	if json.Unmarshal(p.TargetInfo, &info) != nil || info.TargetID == "" {
		return
	}
	t := b.tabs.find(info.TargetID)
	isNew := t == nil
	if isNew {
		t = &target{ID: info.TargetID}
		b.tabs.all = append(b.tabs.all, t)
	}
	t.Type, t.Title, t.URL, t.OpenerID, t.raw = info.Type, info.Title, info.URL, info.OpenerID, p.TargetInfo
	if isNew && t.Type == "page" {
		b.enforceLimitLocked(t.ID)
		if b.running {
			go b.watchDialogs(t.ID)
		}
	}
	b.sendTabsLocked()
}

// livePages are the pages not being closed.
func (b *Browser) livePages() []*target {
	var out []*target
	for _, t := range b.tabs.pages() {
		if !b.closing[t.ID] {
			out = append(out, t)
		}
	}
	return out
}

// closeOldestLocked closes the oldest page the agent is not in and that is
// not keep. It returns false when there is none.
func (b *Browser) closeOldestLocked(keep string) bool {
	for _, t := range b.livePages() {
		if t.ID == b.agentTab || t.ID == keep {
			continue
		}
		b.closing[t.ID] = true
		b.logf("page limit: closing the oldest page")
		id := t.ID
		b.callLocked("Target.closeTarget", map[string]any{"targetId": id}, "", func(r json.RawMessage, err *CDPError) {
			// A page that did not close counts again.
			if err != nil || string(exactParams(r)["success"]) == "false" {
				delete(b.closing, id)
			}
		})
		return true
	}
	return false
}

// makeRoomLocked runs before a new page is made: with PageLimit pages open
// the oldest page the agent is not in closes first.
func (b *Browser) makeRoomLocked() {
	for len(b.livePages()) >= PageLimit {
		if !b.closeOldestLocked("") {
			return
		}
	}
}

// enforceLimitLocked closes pages over PageLimit after a page came by
// itself (a popup).
func (b *Browser) enforceLimitLocked(newest string) {
	for len(b.livePages()) > PageLimit {
		if !b.closeOldestLocked(newest) {
			return
		}
	}
}

// cleanText keeps the characters a single-line (or multi-line) member may
// hold and cuts at max bytes on a character boundary.
func cleanText(s string, maxBytes int, multi bool) string {
	s = strings.ToValidUTF8(s, "\uFFFD")
	s = strings.Map(func(r rune) rune {
		if multi && (r == '\t' || r == '\n' || r == '\r') {
			return r
		}
		// Format characters (bidirectional controls, zero-width) and
		// line or paragraph separators go too.
		if r <= 0x1F || (r >= 0x7F && r <= 0x9F) || unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp) {
			return -1
		}
		return r
	}, s)
	if len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

// validID reports whether a CDP id fits a target member of the browser
// messages.
func validID(s string) bool {
	if s == "" || len(s) > proto.BrowserTargetBytes {
		return false
	}
	for _, r := range s {
		ok := r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '_' || r == '.' || r == '-'
		if !ok {
			return false
		}
	}
	return true
}

// tabsLocked is the browserTabs message of now.
func (b *Browser) tabsLocked() proto.BrowserTabs {
	out := proto.BrowserTabs{Tabs: []proto.BrowserTab{}}
	seen := map[string]bool{}
	for _, t := range b.tabs.pages() {
		if len(out.Tabs) == proto.BrowserTabsMax || !validID(t.ID) {
			continue
		}
		opener := t.OpenerID
		if !validID(opener) {
			opener = ""
		}
		out.Tabs = append(out.Tabs, proto.BrowserTab{
			ID: t.ID, Title: cleanText(t.Title, proto.BrowserTitleBytes, false),
			URL: cleanText(t.URL, proto.BrowserURLBytes, false), Loading: t.Loading, OpenerID: opener,
		})
		seen[t.ID] = true
	}
	if seen[b.agentTab] {
		out.AgentTarget = b.agentTab
	}
	if seen[b.watch.target] {
		out.Viewed = b.watch.target
	}
	return out
}

func (b *Browser) sendTabsLocked() {
	if b.host != nil {
		b.host.queue(b.tabsLocked(), nil)
	}
}

// emitLocked sends one browserEvent, or keeps it while no host is
// connected. Typed text and file names are never in it.
func (b *Browser) emitLocked(ev proto.BrowserEvent) {
	ev.Detail = cleanText(proto.BrowserEventDetail(ev.Method, ev.Detail), proto.BrowserDetailBytes, false)
	ev.URL = cleanText(ev.URL, proto.BrowserURLBytes, false)
	if !validID(ev.Target) {
		ev.Target = ""
	}
	if ev.Validate() != nil {
		return
	}
	if b.host != nil {
		b.host.queue(ev, nil)
		return
	}
	if len(b.events) == HeldEvents {
		b.events = b.events[1:]
		b.eventsLost++
	}
	b.events = append(b.events, ev)
}

// tracedMethods change state without the lock holding them; they are steps
// too. Their values are never in the step.
var tracedMethods = map[string]bool{
	"Page.close":                  true,
	"Page.stopLoading":            true,
	"Storage.setCookies":          true,
	"Storage.clearCookies":        true,
	"Network.setCookie":           true,
	"Network.setCookies":          true,
	"Network.deleteCookies":       true,
	"Network.clearBrowserCookies": true,
	"Fetch.fulfillRequest":        true,
	"Fetch.continueRequest":       true,
	"Fetch.failRequest":           true,
}

// agentStepLocked writes the browserEvent of an agent command that changes
// state, and notes the page the agent works in. Of the
// pointer and key events only the press is a step (mousePressed, keyDown,
// rawKeyDown, touchStart), so moving the mouse fills no trace.
func (b *Browser) agentStepLocked(m agentMessage) {
	if !stepMethod(m.method) && !tracedMethods[m.method] && !strings.HasPrefix(m.method, "Emulation.") {
		return
	}
	var p struct {
		Type     string `json:"type"`
		Key      string `json:"key"`
		URL      string `json:"url"`
		TargetID string `json:"targetId"`
	}
	_ = json.Unmarshal(m.params, &p)
	switch m.method {
	case "Input.dispatchMouseEvent":
		if p.Type != "mousePressed" {
			return
		}
	case "Input.dispatchKeyEvent":
		// char types text: a step, without the text.
		if p.Type != "keyDown" && p.Type != "rawKeyDown" && p.Type != "char" {
			return
		}
	case "Input.dispatchTouchEvent":
		if p.Type != "touchStart" {
			return
		}
	}
	tid := p.TargetID
	if s := b.sessions[m.sessionID]; m.sessionID != "" && s != nil {
		tid = s.target
	}
	url := ""
	if t := b.tabs.find(tid); t != nil {
		url = t.URL
		if t.Type == "page" && m.method != "Target.closeTarget" && b.agentTab != tid {
			b.agentTab = tid
			b.sendTabsLocked()
		}
	}
	if m.method == "Page.navigate" || m.method == "Target.createTarget" {
		url = p.URL
	}
	detail := ""
	if m.method == "Input.dispatchKeyEvent" && p.Type != "char" {
		detail = p.Key
	}
	if scriptMethods[m.method] {
		detail = scriptDetail(m.params)
	}
	b.emitLocked(proto.BrowserEvent{Actor: "agent", Method: m.method, Target: tid, URL: url, Detail: detail})
}
