package proto

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"path"
	"slices"
	"strings"
	"unicode"
)

// The agent browser channel, PortBrowser.
//
// Every frame has the header of the control port (frame.go): a 4-byte
// big-endian length and a type byte. A frame of FrameTypeJSON carries one
// JSON message of at most MaxPayload bytes. A browserFrame message is
// followed at once by one frame of FrameTypeBrowserBody that carries its
// JPEG picture, at most BrowserBodyBytes bytes. A body frame anywhere else,
// a JSON frame where a body must come, an unknown frame type, an unknown
// message type or a message that breaks its schema is refused, and the
// reader refuses every later call: the stream is closed.
//
// The Swift side is AviaryKit's Guest/BrowserMessage.swift. The sample bytes
// in browser_test.go and BrowserMessageTests.swift are the same.

// FrameTypeBrowserBody is the frame type of a browserFrame's JPEG body.
//
// The body's frame type. 0x02, the next free type.
const FrameTypeBrowserBody byte = 0x02

// Limits of the browser channel. Every number here. The
// Swift side (BrowserLimits) has the same numbers.
const (
	// BrowserBodyBytes is the largest JPEG body: 8 MiB.
	BrowserBodyBytes = 8 << 20
	// BrowserTabsMax is the most page targets of a run.
	BrowserTabsMax = 20
	// BrowserTargetBytes is the longest target, dialog or download id.
	BrowserTargetBytes = 64
	// BrowserTitleBytes is the longest tab title.
	BrowserTitleBytes = 1024
	// BrowserURLBytes is the longest URL.
	BrowserURLBytes = 8192
	// BrowserDialogBytes is the longest dialog message, default prompt or
	// prompt answer.
	BrowserDialogBytes = 8192
	// BrowserTextBytes is the longest text of one browserInput of kind text.
	BrowserTextBytes = 64 << 10
	// BrowserKeyBytes is the longest key or code name of a key event.
	BrowserKeyBytes = 64
	// BrowserKeyTextBytes is the longest text of one key event.
	BrowserKeyTextBytes = 16
	// BrowserAutocompleteBytes is the longest autocomplete attribute.
	BrowserAutocompleteBytes = 256
	// BrowserHostBytes is the longest host name (RFC 1035).
	BrowserHostBytes = 253
	// BrowserDownloadsMax is the most downloads in one browserDownloads.
	BrowserDownloadsMax = 100
	// BrowserNameBytes is the longest download file name.
	BrowserNameBytes = 255
	// BrowserMethodBytes is the longest CDP method name in browserEvent, the
	// limit of the trace's BrowserStep.
	BrowserMethodBytes = 64
	// BrowserDetailBytes is the longest detail of a browserEvent, the limit
	// of the trace's BrowserStep, so a step that passes the wire is
	// never dropped from the trace for its detail.
	BrowserDetailBytes = 200
	// BrowserConsoleBytes is the longest text of a browserConsole.
	BrowserConsoleBytes = 4096
	// BrowserFrameSide is the largest width or height of a picture, in the
	// header and in the JPEG's own SOF marker. The number 4096.
	BrowserFrameSide = 4096
	// BrowserViewSide is the largest viewport width or height, in points
	// The same number as BrowserFrameSide.
	BrowserViewSide = BrowserFrameSide
	// BrowserViewMin is the smallest viewport width or height, in points.
	// 32, the app's size step.
	BrowserViewMin = 32
	// BrowserScaleMax is the largest backing scale of the host's screen.
	BrowserScaleMax = 3
	// BrowserCoordinate is the largest x or y of a mouse or wheel event.
	BrowserCoordinate = 65535
	// BrowserWheelDelta is the largest wheel delta, either way.
	BrowserWheelDelta = 100_000
	// BrowserModifiers is the largest CDP modifier mask (Alt, Ctrl, Meta,
	// Shift).
	BrowserModifiers = 15
	// BrowserClickCount is the largest click count.
	BrowserClickCount = 3
	// BrowserKeyCode is the largest Windows virtual key code.
	BrowserKeyCode = 255
	// BrowserSelectionBytes is the longest copied selection. The
	// guest cuts a longer one on a character boundary.
	BrowserSelectionBytes = 64 << 10
	// BrowserAcceptBytes is the longest accept attribute of a file chooser.
	BrowserAcceptBytes = 1024
	// BrowserRealmBytes is the longest realm of an HTTP sign-in request.
	BrowserRealmBytes = 1024
	// BrowserSchemeBytes is the longest scheme of an HTTP sign-in request.
	BrowserSchemeBytes = 64
	// BrowserChooserPathsMax is the most paths of one file chooser answer.
	BrowserChooserPathsMax = 100
	// BrowserPathBytes is the longest path of a file chooser answer.
	BrowserPathBytes = 4096
	// BrowserUserBytes is the longest user name of an HTTP sign-in answer.
	BrowserUserBytes = 1024
	// BrowserPasswordBytes is the longest password of an HTTP sign-in
	// answer.
	BrowserPasswordBytes = 1024
)

const (
	contextGuestBrowser = "browser, guest to host"
	contextHostBrowser  = "browser, host to guest"
)

// GuestBrowser is a browser message from the guest to the host.
type GuestBrowser interface {
	Message
	guestBrowser()
}

// HostBrowser is a browser message from the host to the guest.
type HostBrowser interface {
	Message
	hostBrowser()
}

// Messages, guest to host.

// BrowserTab is one page target.
type BrowserTab struct {
	ID       string
	Title    string
	URL      string
	Loading  bool
	OpenerID string // empty when the page has no opener
}

// BrowserTabs is the list of page targets, the one the agent works in and
// the one the host watches (empty when none).
type BrowserTabs struct {
	Tabs        []BrowserTab
	AgentTarget string
	Viewed      string
}

// BrowserFrame is one screencast picture of Target. Body is the JPEG; on the
// wire it is the frame that follows the message.
type BrowserFrame struct {
	Target string
	Seq    int64
	Width  int64
	Height int64
	Body   []byte
}

// BrowserFocus says what kind of field has the focus in Target.
type BrowserFocus struct {
	Target       string
	Kind         string // none, text or secret
	Autocomplete string
	Host         string
	// Echo is the N of the last host input the guest handled before this
	// report was probed: the host holds printable keys until a report
	// echoes its last focus-moving input. 0 is none and is left off the
	// wire, so an older guest's report never releases a key.
	Echo int64
	// Field names the focused field in its frame for the page's life: the host sends it back with each printable key, and the
	// guest drops a key whose field is no longer the focused one. "" is no
	// field and is left off the wire.
	Field string
	// Reason says why a secret field is secret: type,
	// autocomplete, name, style, sticky, frame or shadow. "" otherwise.
	Reason string
	// Dropped says the guest dropped printable keys because the focus was
	// not the field the host sent them for. False is left off.
	Dropped bool
}

// BrowserDialog is a JavaScript dialog that Target opened.
//
// The field is named "type", which is the member that
// names the message. On the wire it is "dialogType".
type BrowserDialog struct {
	Target        string
	ID            string
	DialogType    string // alert, confirm, prompt or beforeunload
	Message       string
	DefaultPrompt string
}

// BrowserFileChooser is a file chooser that Target opened. Accept is
// the input's accept attribute, empty when it has none.
type BrowserFileChooser struct {
	Target   string
	ID       string
	Multiple bool
	Accept   string
}

// BrowserAuth is an HTTP sign-in request of a site that Target loads.
type BrowserAuth struct {
	Target string
	ID     string
	Host   string
	Realm  string
	Scheme string
}

// BrowserSelection is the selected text of Target, at most
// BrowserSelectionBytes.
type BrowserSelection struct {
	Target string
	Text   string
}

// BrowserDownload is one download.
type BrowserDownload struct {
	ID    string
	Name  string
	Bytes int64
	Total int64  // 0 when not known
	State string // inProgress, completed or canceled
}

// BrowserDownloads is the list of downloads.
type BrowserDownloads struct {
	Items []BrowserDownload
}

// BrowserEvent is one browser step for the trace. It never holds
// typed text or file names.
type BrowserEvent struct {
	Actor  string // agent or person
	Method string
	Target string
	URL    string
	Detail string
}

// BrowserConsole is one console message or uncaught exception of the watched
// tab. It is for the person's console drawer only and never reaches the
// trace. Level is log, info, warning, error or debug; an uncaught exception
// is error. Line is 0 when unknown; TS is Unix time in milliseconds.
type BrowserConsole struct {
	Target string
	Level  string
	Text   string
	URL    string
	Line   int64
	TS     int64
}

// Messages, host to guest.

// BrowserWatch asks for the screencast of Target, or stops it when Target is
// empty (how the host stops watching).
type BrowserWatch struct {
	Target    string
	MaxWidth  int64
	MaxHeight int64
	// ViewWidth and ViewHeight are the pane's size in points and Scale the
	// Mac's backing scale: the guest sizes the watched page's
	// viewport to them. The three are optional members, present together
	// or not at all (0 is none and is left off the wire), so an older host
	// that sends none keeps Chromium's window size.
	ViewWidth  int64
	ViewHeight int64
	Scale      int64
}

// BrowserInput is one input event of the person, with the CDP fields of its
// kind. The members on the wire are those of the kind only:
//
//	mouse: target, kind, event, x, y, button, clickCount, modifiers
//	wheel: target, kind, x, y, deltaX, deltaY, modifiers
//	key:   target, kind, event, key, code, text, keyCode, modifiers
//	text:  target, kind, text
//
// the exact CDP fields; these are those of
// Input.dispatchMouseEvent, Input.dispatchKeyEvent and Input.insertText.
type BrowserInput struct {
	Target     string
	Kind       string
	Event      string
	X, Y       int64
	Button     string
	ClickCount int64
	DeltaX     int64
	DeltaY     int64
	Key        string
	Code       string
	Text       string
	KeyCode    int64
	Modifiers  int64
	// N numbers the host's inputs and actions of one run, increasing.
	// 0 is none and is left off the wire.
	N int64
	// Field and Secret (key and text only): the focused field the
	// host sends a printable key for, and whether it treats that field as
	// secret. "" and false are left off the wire.
	Field  string
	Secret bool
}

// BrowserAction is one action of the person on the browser.
type BrowserAction struct {
	Kind       string
	Target     string
	URL        string
	DownloadID string
	// N numbers the action among the host's inputs; 0 is none.
	N int64
}

// BrowserDialogAnswer answers the dialog ID.
type BrowserDialogAnswer struct {
	ID         string
	Accept     bool
	PromptText string
}

// BrowserFileChooserAnswer answers the file chooser ID: Cancel, or the
// Paths to give it. The guest takes only paths inside the run's project
// folder or the download folder.
type BrowserFileChooserAnswer struct {
	ID     string
	Cancel bool
	Paths  []string
}

// BrowserAuthAnswer answers the HTTP sign-in request ID: Cancel, or a user
// and password. The password is always a fake made on the host.
type BrowserAuthAnswer struct {
	ID       string
	Cancel   bool
	User     string
	Password string
}

// BrowserLock takes (Held) or gives back the control lock. Epoch
// names one Take control of the person; the heartbeat repeats it. A guest that gave the lock back on its own never locks again for the
// same epoch.
type BrowserLock struct {
	Held  bool
	Epoch int64
}

// BrowserLockState is the guest's lock state: sent when
// the guest takes the lock, and when it gives it back, with the reason
// ("host" when the host released it, "host quiet" when the host sent no
// heartbeat for 10 s, "host replaced" when a new host connection came).
type BrowserLockState struct {
	Held   bool
	Epoch  int64
	Reason string
}

// BrowserProfile asks the guest to restore or save the profile.
//
// The member's name. It is "action".
type BrowserProfile struct {
	Action string // restore or save
	// StartPage (restore only) is the page the first tab opens:
	// an http or https URL, or "about:blank" for a blank tab. "" is none
	// and is left off the wire; the guest then opens StartURL, as before.
	StartPage string
}

// The values of the choice members.
var (
	browserFocusKinds    = []string{"none", "text", "secret"}
	browserFocusReasons  = []string{"type", "autocomplete", "name", "style", "sticky", "frame", "shadow"}
	browserDialogTypes   = []string{"alert", "confirm", "prompt", "beforeunload"}
	browserConsoleLevels = []string{"log", "info", "warning", "error", "debug"}
	browserDownloadKind  = []string{"inProgress", "completed", "canceled"}
	browserActors        = []string{"agent", "person"}
	browserLockReasons   = []string{"taken", "host", "host quiet", "host replaced"}
	browserInputKinds    = []string{"mouse", "wheel", "key", "text"}
	browserMouseEvents   = []string{"mousePressed", "mouseReleased", "mouseMoved"}
	browserMouseButtons  = []string{"none", "left", "middle", "right", "back", "forward"}
	browserKeyEvents     = []string{"keyDown", "keyUp", "rawKeyDown", "char"}
	browserActionKinds   = []string{"new", "close", "activate", "navigate", "back", "forward",
		"reload", "moveDownload", "copySelection"}
	browserProfileActions = []string{"restore", "save", "off"}
)

// BrowserKeyDetails are the only details a browserEvent of an Input.*
// method may carry: named keys that type nothing. Any other
// detail of such a step is dropped, so typed text never reaches the trace.
// The Swift side has the same list (BrowserStep.keyDetails).
var BrowserKeyDetails = []string{
	"Enter", "Tab", "Backspace", "Delete", "Escape", "Insert",
	"ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
	"Home", "End", "PageUp", "PageDown",
	"F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
}

// BrowserEventDetail returns detail as a step of method may carry it: for
// an Input.* method only a name of BrowserKeyDetails, and for
// DOM.setFileInputFiles nothing; anything else becomes empty.
func BrowserEventDetail(method, detail string) string {
	switch {
	case method == "DOM.setFileInputFiles":
		return ""
	case strings.HasPrefix(method, "Input.") && !slices.Contains(BrowserKeyDetails, detail):
		return ""
	}
	return detail
}

// CleanDownloadName drops the control, format (bidirectional controls among
// them) and line or paragraph separator characters of a download name. The Swift side drops the same categories.
func CleanDownloadName(name string) string {
	return strings.Map(func(r rune) rune {
		if unicode.In(r, unicode.Cc, unicode.Cf, unicode.Zl, unicode.Zp) {
			return -1
		}
		return r
	}, name)
}

// browserInputKeys are the members of a browserInput of each kind, "type"
// left out.
var browserInputKeys = map[string][]string{
	"mouse": {"target", "kind", "event", "x", "y", "button", "clickCount", "modifiers"},
	"wheel": {"target", "kind", "x", "y", "deltaX", "deltaY", "modifiers"},
	"key":   {"target", "kind", "event", "key", "code", "text", "keyCode", "modifiers"},
	"text":  {"target", "kind", "text"},
}

func (BrowserTabs) Type() string         { return "browserTabs" }
func (BrowserFrame) Type() string        { return "browserFrame" }
func (BrowserFocus) Type() string        { return "browserFocus" }
func (BrowserDialog) Type() string       { return "browserDialog" }
func (BrowserDownloads) Type() string    { return "browserDownloads" }
func (BrowserEvent) Type() string        { return "browserEvent" }
func (BrowserConsole) Type() string      { return "browserConsole" }
func (BrowserWatch) Type() string        { return "browserWatch" }
func (BrowserInput) Type() string        { return "browserInput" }
func (BrowserAction) Type() string       { return "browserAction" }
func (BrowserDialogAnswer) Type() string { return "browserDialogAnswer" }
func (BrowserLock) Type() string         { return "browserLock" }
func (BrowserProfile) Type() string      { return "browserProfile" }

func (BrowserFileChooser) Type() string       { return "browserFileChooser" }
func (BrowserAuth) Type() string              { return "browserAuth" }
func (BrowserSelection) Type() string         { return "browserSelection" }
func (BrowserLockState) Type() string         { return "browserLockState" }
func (BrowserFileChooserAnswer) Type() string { return "browserFileChooserAnswer" }
func (BrowserAuthAnswer) Type() string        { return "browserAuthAnswer" }

func (BrowserFileChooser) guestBrowser()      {}
func (BrowserAuth) guestBrowser()             {}
func (BrowserSelection) guestBrowser()        {}
func (BrowserLockState) guestBrowser()        {}
func (BrowserFileChooserAnswer) hostBrowser() {}
func (BrowserAuthAnswer) hostBrowser()        {}

func (m BrowserFileChooser) members() map[string]value {
	return map[string]value{
		"target":   stringValue(m.Target),
		"id":       stringValue(m.ID),
		"multiple": boolValue(m.Multiple),
		"accept":   stringValue(m.Accept),
	}
}

func (m BrowserAuth) members() map[string]value {
	return map[string]value{
		"target": stringValue(m.Target),
		"id":     stringValue(m.ID),
		"host":   stringValue(m.Host),
		"realm":  stringValue(m.Realm),
		"scheme": stringValue(m.Scheme),
	}
}

func (m BrowserSelection) members() map[string]value {
	return map[string]value{"target": stringValue(m.Target), "text": stringValue(m.Text)}
}

func (m BrowserLockState) members() map[string]value {
	return map[string]value{"held": boolValue(m.Held), "epoch": intValue(m.Epoch), "reason": stringValue(m.Reason)}
}

func (m BrowserFileChooserAnswer) members() map[string]value {
	return map[string]value{
		"id":     stringValue(m.ID),
		"cancel": boolValue(m.Cancel),
		"paths":  stringsValue(m.Paths),
	}
}

func (m BrowserAuthAnswer) members() map[string]value {
	return map[string]value{
		"id":       stringValue(m.ID),
		"cancel":   boolValue(m.Cancel),
		"user":     stringValue(m.User),
		"password": stringValue(m.Password),
	}
}

func (m BrowserFileChooser) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.target(m.ID, "id", false),
		c.str(m.Accept, "accept", singleLine, BrowserAcceptBytes, true),
	)
}

func (m BrowserAuth) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.target(m.ID, "id", false),
		c.str(m.Host, "host", visibleASCII, BrowserHostBytes, false),
		c.str(m.Realm, "realm", singleLine, BrowserRealmBytes, true),
		c.str(m.Scheme, "scheme", identifier, BrowserSchemeBytes, false),
	)
}

func (m BrowserLockState) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.integer(m.Epoch, "epoch", 1, MaxSafeInteger),
		c.choice(m.Reason, "reason", browserLockReasons...),
	)
}

func (m BrowserSelection) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.str(m.Text, "text", multiLine, BrowserSelectionBytes, true),
	)
}

// Validate refuses paths with cancel, no path without it, and a path that
// is not absolute, not clean or holds "..". Where a path may lie is the
// guest's check (browser.chooserPath), which opens it without links.
func (m BrowserFileChooserAnswer) Validate() error {
	c := newCheck(contextHostBrowser, m)
	if err := firstError(
		c.target(m.ID, "id", false),
		c.count(len(m.Paths), "paths", BrowserChooserPathsMax),
	); err != nil {
		return err
	}
	if m.Cancel != (len(m.Paths) == 0) {
		return refuse(c.context, "%q does not fit %q", "paths", "cancel")
	}
	for _, p := range m.Paths {
		if err := firstError(
			c.str(p, "paths", absolutePath, BrowserPathBytes, false),
			c.str(p, "paths", singleLine, BrowserPathBytes, false),
		); err != nil {
			return err
		}
		if path.Clean(p) != p || slices.Contains(strings.Split(p, "/"), "..") {
			return refuse(c.context, "%q holds a path that is not clean", "paths")
		}
	}
	return nil
}

// Validate refuses a user or password with cancel.
func (m BrowserAuthAnswer) Validate() error {
	c := newCheck(contextHostBrowser, m)
	if err := firstError(
		c.target(m.ID, "id", false),
		c.str(m.User, "user", singleLine, BrowserUserBytes, true),
		c.str(m.Password, "password", singleLine, BrowserPasswordBytes, true),
	); err != nil {
		return err
	}
	if m.Cancel && (m.User != "" || m.Password != "") {
		return refuse(c.context, "%q does not fit %q", "user", "cancel")
	}
	return nil
}

func (BrowserTabs) guestBrowser()        {}
func (BrowserFrame) guestBrowser()       {}
func (BrowserFocus) guestBrowser()       {}
func (BrowserDialog) guestBrowser()      {}
func (BrowserDownloads) guestBrowser()   {}
func (BrowserEvent) guestBrowser()       {}
func (BrowserConsole) guestBrowser()     {}
func (BrowserWatch) hostBrowser()        {}
func (BrowserInput) hostBrowser()        {}
func (BrowserAction) hostBrowser()       {}
func (BrowserDialogAnswer) hostBrowser() {}
func (BrowserLock) hostBrowser()         {}
func (BrowserProfile) hostBrowser()      {}

func boolValue(b bool) value { return value{kind: kindBool, b: b} }

func (m BrowserTabs) members() map[string]value {
	tabs := make([]value, 0, len(m.Tabs))
	for _, t := range m.Tabs {
		tabs = append(tabs, objectValue(map[string]value{
			"id":       stringValue(t.ID),
			"title":    stringValue(t.Title),
			"url":      stringValue(t.URL),
			"loading":  boolValue(t.Loading),
			"openerId": stringValue(t.OpenerID),
		}))
	}
	return map[string]value{
		"tabs":        arrayValue(tabs),
		"agentTarget": stringValue(m.AgentTarget),
		"viewed":      stringValue(m.Viewed),
	}
}

func (m BrowserFrame) members() map[string]value {
	return map[string]value{
		"target": stringValue(m.Target),
		"seq":    intValue(m.Seq),
		"width":  intValue(m.Width),
		"height": intValue(m.Height),
	}
}

func (m BrowserFocus) members() map[string]value {
	out := map[string]value{
		"target":       stringValue(m.Target),
		"kind":         stringValue(m.Kind),
		"autocomplete": stringValue(m.Autocomplete),
		"host":         stringValue(m.Host),
	}
	if m.Echo != 0 {
		out["echo"] = intValue(m.Echo)
	}
	if m.Field != "" {
		out["field"] = stringValue(m.Field)
	}
	if m.Reason != "" {
		out["reason"] = stringValue(m.Reason)
	}
	if m.Dropped {
		out["dropped"] = boolValue(true)
	}
	return out
}

func (m BrowserDialog) members() map[string]value {
	return map[string]value{
		"target":        stringValue(m.Target),
		"id":            stringValue(m.ID),
		"dialogType":    stringValue(m.DialogType),
		"message":       stringValue(m.Message),
		"defaultPrompt": stringValue(m.DefaultPrompt),
	}
}

func (m BrowserDownloads) members() map[string]value {
	items := make([]value, 0, len(m.Items))
	for _, d := range m.Items {
		items = append(items, objectValue(map[string]value{
			"id":    stringValue(d.ID),
			"name":  stringValue(CleanDownloadName(d.Name)),
			"bytes": intValue(d.Bytes),
			"total": intValue(d.Total),
			"state": stringValue(d.State),
		}))
	}
	return map[string]value{"items": arrayValue(items)}
}

func (m BrowserEvent) members() map[string]value {
	return map[string]value{
		"actor":  stringValue(m.Actor),
		"method": stringValue(m.Method),
		"target": stringValue(m.Target),
		"url":    stringValue(m.URL),
		"detail": stringValue(BrowserEventDetail(m.Method, m.Detail)),
	}
}

func (m BrowserConsole) members() map[string]value {
	return map[string]value{
		"target": stringValue(m.Target),
		"level":  stringValue(m.Level),
		"text":   stringValue(m.Text),
		"url":    stringValue(m.URL),
		"line":   intValue(m.Line),
		"ts":     intValue(m.TS),
	}
}

func (m BrowserWatch) members() map[string]value {
	all := map[string]value{
		"target":    stringValue(m.Target),
		"maxWidth":  intValue(m.MaxWidth),
		"maxHeight": intValue(m.MaxHeight),
	}
	if m.ViewWidth != 0 || m.ViewHeight != 0 || m.Scale != 0 {
		all["viewWidth"] = intValue(m.ViewWidth)
		all["viewHeight"] = intValue(m.ViewHeight)
		all["scale"] = intValue(m.Scale)
	}
	return all
}

func (m BrowserInput) members() map[string]value {
	all := map[string]value{
		"target":     stringValue(m.Target),
		"kind":       stringValue(m.Kind),
		"event":      stringValue(m.Event),
		"x":          intValue(m.X),
		"y":          intValue(m.Y),
		"button":     stringValue(m.Button),
		"clickCount": intValue(m.ClickCount),
		"deltaX":     intValue(m.DeltaX),
		"deltaY":     intValue(m.DeltaY),
		"key":        stringValue(m.Key),
		"code":       stringValue(m.Code),
		"text":       stringValue(m.Text),
		"keyCode":    intValue(m.KeyCode),
		"modifiers":  intValue(m.Modifiers),
	}
	out := map[string]value{}
	for _, k := range browserInputKeys[m.Kind] {
		out[k] = all[k]
	}
	if m.N != 0 {
		out["n"] = intValue(m.N)
	}
	if m.Field != "" {
		out["field"] = stringValue(m.Field)
	}
	if m.Secret {
		out["secret"] = boolValue(true)
	}
	return out
}

func (m BrowserAction) members() map[string]value {
	out := map[string]value{
		"kind":       stringValue(m.Kind),
		"target":     stringValue(m.Target),
		"url":        stringValue(m.URL),
		"downloadId": stringValue(m.DownloadID),
	}
	if m.N != 0 {
		out["n"] = intValue(m.N)
	}
	return out
}

func (m BrowserDialogAnswer) members() map[string]value {
	return map[string]value{
		"id":         stringValue(m.ID),
		"accept":     boolValue(m.Accept),
		"promptText": stringValue(m.PromptText),
	}
}

func (m BrowserLock) members() map[string]value {
	return map[string]value{"held": boolValue(m.Held), "epoch": intValue(m.Epoch)}
}

func (m BrowserProfile) members() map[string]value {
	all := map[string]value{"action": stringValue(m.Action)}
	if m.StartPage != "" {
		all["startPage"] = stringValue(m.StartPage)
	}
	return all
}

// Validation.

// target checks a target, dialog or download id: identifier characters, at
// most BrowserTargetBytes.
func (c check) target(v, field string, allowEmpty bool) error {
	return c.str(v, field, identifier, BrowserTargetBytes, allowEmpty)
}

// Validate refuses more than BrowserTabsMax tabs, an id in two tabs, and an
// agentTarget or viewed that is not empty and names no tab.
func (m BrowserTabs) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	if err := c.count(len(m.Tabs), "tabs", BrowserTabsMax); err != nil {
		return err
	}
	seen := make(map[string]bool, len(m.Tabs))
	for _, t := range m.Tabs {
		if err := firstError(
			c.target(t.ID, "id", false),
			c.str(t.Title, "title", singleLine, BrowserTitleBytes, true),
			c.str(t.URL, "url", singleLine, BrowserURLBytes, true),
			c.target(t.OpenerID, "openerId", true),
		); err != nil {
			return err
		}
		if seen[t.ID] {
			return refuse(c.context, "the id %s is in more than one tab", quoted(t.ID))
		}
		seen[t.ID] = true
	}
	for field, v := range map[string]string{"agentTarget": m.AgentTarget, "viewed": m.Viewed} {
		if v != "" && !seen[v] {
			return refuse(c.context, "%q names no tab", field)
		}
	}
	return nil
}

// Validate checks the header. The body is checked by validBrowserBody.
func (m BrowserFrame) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.integer(m.Seq, "seq", 0, MaxSafeInteger),
		c.integer(m.Width, "width", 1, BrowserFrameSide),
		c.integer(m.Height, "height", 1, BrowserFrameSide),
	)
}

// validBrowserBody refuses a body over BrowserBodyBytes, one that is not a
// JPEG with a frame header (SOF marker), and one whose SOF size differs
// from the message's width and height or passes BrowserFrameSide. It does not decode the picture; the host must still decode it with
// a size limit.
func validBrowserBody(body []byte, width, height int64) error {
	if len(body) > BrowserBodyBytes {
		return &FrameError{Detail: fmt.Sprintf(
			"the browser picture is %d bytes, more than the limit of %d", len(body), BrowserBodyBytes)}
	}
	const context = contextGuestBrowser + ", browserFrame"
	w, h, ok := JPEGSize(body)
	if !ok {
		return refuse(context, "the body is not a JPEG with a frame header")
	}
	if w > BrowserFrameSide || h > BrowserFrameSide {
		return refuse(context, "the picture is %d x %d, more than %d", w, h, BrowserFrameSide)
	}
	if int64(w) != width || int64(h) != height {
		return refuse(context, "the picture is %d x %d, not the %d x %d of the header", w, h, width, height)
	}
	return nil
}

// JPEGSize walks the markers of a JPEG up to its first frame header (SOF0
// to SOF15 without DHT, JPG and DAC) and returns the width and height it
// gives. ok is false for anything else: no SOI, a segment cut short, a scan
// or the end before a frame header. Each step moves forward at least two
// bytes, so the walk ends within len(body) steps.
func JPEGSize(body []byte) (width, height int, ok bool) {
	if len(body) < 2 || body[0] != 0xFF || body[1] != 0xD8 {
		return 0, 0, false
	}
	i := 2
	for i < len(body) {
		if body[i] != 0xFF {
			return 0, 0, false
		}
		// Fill bytes: any number of 0xFF before the marker.
		for i < len(body) && body[i] == 0xFF {
			i++
		}
		if i >= len(body) {
			return 0, 0, false
		}
		marker := body[i]
		i++
		switch {
		case marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7):
			continue // no length
		case marker == 0xD9 || marker == 0xDA || marker == 0x00 || marker == 0xD8:
			return 0, 0, false
		}
		if i+2 > len(body) {
			return 0, 0, false
		}
		length := int(body[i])<<8 | int(body[i+1])
		if length < 2 || i+length > len(body) {
			return 0, 0, false
		}
		if marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
			if length < 7 {
				return 0, 0, false
			}
			height = int(body[i+3])<<8 | int(body[i+4])
			width = int(body[i+5])<<8 | int(body[i+6])
			if width == 0 || height == 0 {
				return 0, 0, false
			}
			return width, height, true
		}
		i += length
	}
	return 0, 0, false
}

func (m BrowserFocus) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.choice(m.Kind, "kind", browserFocusKinds...),
		c.str(m.Autocomplete, "autocomplete", singleLine, BrowserAutocompleteBytes, true),
		c.str(m.Host, "host", visibleASCII, BrowserHostBytes, true),
		c.integer(m.Echo, "echo", 0, MaxSafeInteger),
		c.target(m.Field, "field", true),
		m.reasonError(c),
	)
}

// reasonError refuses a reason that is not one of the list, and one on a
// field that is not secret.
func (m BrowserFocus) reasonError(c check) error {
	if m.Reason == "" {
		return nil
	}
	if m.Kind != "secret" {
		return refuse(c.context, "%q is set on a field that is not secret", "reason")
	}
	return c.choice(m.Reason, "reason", browserFocusReasons...)
}

func (m BrowserDialog) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.target(m.ID, "id", false),
		c.choice(m.DialogType, "dialogType", browserDialogTypes...),
		c.str(m.Message, "message", multiLine, BrowserDialogBytes, true),
		c.str(m.DefaultPrompt, "defaultPrompt", multiLine, BrowserDialogBytes, true),
	)
}

// Validate refuses more than BrowserDownloadsMax items, an id in two items, a
// name with '/' or that is "." or "..", and numbers out of range.
func (m BrowserDownloads) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	if err := c.count(len(m.Items), "items", BrowserDownloadsMax); err != nil {
		return err
	}
	seen := make(map[string]bool, len(m.Items))
	for _, d := range m.Items {
		if err := firstError(
			c.target(d.ID, "id", false),
			c.str(CleanDownloadName(d.Name), "name", singleLine, BrowserNameBytes, false),
			c.integer(d.Bytes, "bytes", 0, MaxSafeInteger),
			c.integer(d.Total, "total", 0, MaxSafeInteger),
			c.choice(d.State, "state", browserDownloadKind...),
		); err != nil {
			return err
		}
		// A name is checked as it goes on the wire: without the characters
		// CleanDownloadName drops. A leading dot (.envrc, ..) is refused.
		if clean := CleanDownloadName(d.Name); clean == "" || strings.Contains(clean, "/") || clean[0] == '.' {
			return refuse(c.context, "%q is not a file name", "name")
		}
		if seen[d.ID] {
			return refuse(c.context, "the id %s is in more than one item", quoted(d.ID))
		}
		seen[d.ID] = true
	}
	return nil
}

func (m BrowserEvent) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.choice(m.Actor, "actor", browserActors...),
		c.str(m.Method, "method", identifier, BrowserMethodBytes, false),
		c.target(m.Target, "target", true),
		c.str(m.URL, "url", singleLine, BrowserURLBytes, true),
		c.str(m.Detail, "detail", singleLine, BrowserDetailBytes, true),
	)
}

func (m BrowserConsole) Validate() error {
	c := newCheck(contextGuestBrowser, m)
	return firstError(
		c.target(m.Target, "target", false),
		c.choice(m.Level, "level", browserConsoleLevels...),
		c.str(m.Text, "text", multiLine, BrowserConsoleBytes, true),
		c.str(m.URL, "url", singleLine, BrowserURLBytes, true),
		c.integer(m.Line, "line", 0, 1<<31-1),
		c.integer(m.TS, "ts", 0, 1<<53-1),
	)
}

func (m BrowserWatch) Validate() error {
	c := newCheck(contextHostBrowser, m)
	return firstError(
		c.target(m.Target, "target", true),
		c.integer(m.MaxWidth, "maxWidth", 1, BrowserFrameSide),
		c.integer(m.MaxHeight, "maxHeight", 1, BrowserFrameSide),
		m.viewError(c),
	)
}

// viewError checks the optional view members: none, or all three in range.
func (m BrowserWatch) viewError(c check) error {
	if m.ViewWidth == 0 && m.ViewHeight == 0 && m.Scale == 0 {
		return nil
	}
	return firstError(
		c.integer(m.ViewWidth, "viewWidth", BrowserViewMin, BrowserViewSide),
		c.integer(m.ViewHeight, "viewHeight", BrowserViewMin, BrowserViewSide),
		c.integer(m.Scale, "scale", 1, BrowserScaleMax),
	)
}

// Validate checks the members of the kind. Members of other kinds must be
// zero, so that what is sent is all there is.
func (m BrowserInput) Validate() error {
	c := newCheck(contextHostBrowser, m)
	if err := firstError(
		c.target(m.Target, "target", false),
		c.choice(m.Kind, "kind", browserInputKinds...),
		c.integer(m.N, "n", 0, MaxSafeInteger),
		c.target(m.Field, "field", true),
	); err != nil {
		return err
	}
	if (m.Field != "" || m.Secret) && m.Kind != "key" && m.Kind != "text" {
		return refuse(c.context, "%q and %q go with a key or text only", "field", "secret")
	}
	used := map[string]bool{}
	for _, k := range browserInputKeys[m.Kind] {
		used[k] = true
	}
	var errs []error
	if used["event"] {
		events := browserMouseEvents
		if m.Kind == "key" {
			events = browserKeyEvents
		}
		errs = append(errs, c.choice(m.Event, "event", events...))
	}
	if used["x"] {
		errs = append(errs,
			c.integer(m.X, "x", 0, BrowserCoordinate),
			c.integer(m.Y, "y", 0, BrowserCoordinate),
			c.integer(m.Modifiers, "modifiers", 0, BrowserModifiers))
	}
	if used["button"] {
		errs = append(errs,
			c.choice(m.Button, "button", browserMouseButtons...),
			c.integer(m.ClickCount, "clickCount", 0, BrowserClickCount))
	}
	if used["deltaX"] {
		errs = append(errs,
			c.integer(m.DeltaX, "deltaX", -BrowserWheelDelta, BrowserWheelDelta),
			c.integer(m.DeltaY, "deltaY", -BrowserWheelDelta, BrowserWheelDelta))
	}
	if used["key"] {
		errs = append(errs,
			c.str(m.Key, "key", singleLine, BrowserKeyBytes, false),
			c.str(m.Code, "code", identifier, BrowserKeyBytes, true),
			c.str(m.Text, "text", multiLine, BrowserKeyTextBytes, true),
			c.integer(m.KeyCode, "keyCode", 0, BrowserKeyCode),
			c.integer(m.Modifiers, "modifiers", 0, BrowserModifiers))
	}
	if m.Kind == "text" {
		errs = append(errs, c.str(m.Text, "text", multiLine, BrowserTextBytes, false))
	}
	if err := firstError(errs...); err != nil {
		return err
	}
	unused := BrowserInput{Target: m.Target, Kind: m.Kind, N: m.N, Field: m.Field, Secret: m.Secret}
	trimmed := m
	if used["event"] {
		unused.Event = m.Event
	}
	if used["x"] {
		unused.X, unused.Y, unused.Modifiers = m.X, m.Y, m.Modifiers
	}
	if used["button"] {
		unused.Button, unused.ClickCount = m.Button, m.ClickCount
	}
	if used["deltaX"] {
		unused.DeltaX, unused.DeltaY = m.DeltaX, m.DeltaY
	}
	if used["key"] {
		unused.Key, unused.Code, unused.KeyCode, unused.Modifiers = m.Key, m.Code, m.KeyCode, m.Modifiers
	}
	if used["text"] {
		unused.Text = m.Text
	}
	if unused != trimmed {
		return refuse(c.context, "a member of another kind than %s is set", quoted(m.Kind))
	}
	return nil
}

// Validate checks that the members the kind needs are set and the others
// are empty: new takes an optional url; close, activate, back, forward and
// reload and copySelection a target; navigate a target and a url;
// moveDownload a downloadId.
func (m BrowserAction) Validate() error {
	c := newCheck(contextHostBrowser, m)
	if err := firstError(
		c.choice(m.Kind, "kind", browserActionKinds...),
		c.target(m.Target, "target", true),
		c.str(m.URL, "url", singleLine, BrowserURLBytes, true),
		c.target(m.DownloadID, "downloadId", true),
		c.integer(m.N, "n", 0, MaxSafeInteger),
	); err != nil {
		return err
	}
	needTarget := m.Kind != "new" && m.Kind != "moveDownload"
	takesURL := m.Kind == "new" || m.Kind == "navigate"
	switch {
	case needTarget != (m.Target != ""):
		return refuse(c.context, "%q does not fit the kind %s", "target", quoted(m.Kind))
	case m.Kind == "navigate" && m.URL == "", !takesURL && m.URL != "":
		return refuse(c.context, "%q does not fit the kind %s", "url", quoted(m.Kind))
	case (m.Kind == "moveDownload") != (m.DownloadID != ""):
		return refuse(c.context, "%q does not fit the kind %s", "downloadId", quoted(m.Kind))
	}
	return nil
}

func (m BrowserDialogAnswer) Validate() error {
	c := newCheck(contextHostBrowser, m)
	return firstError(
		c.target(m.ID, "id", false),
		c.str(m.PromptText, "promptText", multiLine, BrowserDialogBytes, true),
	)
}

func (m BrowserLock) Validate() error {
	c := newCheck(contextHostBrowser, m)
	return c.integer(m.Epoch, "epoch", 1, MaxSafeInteger)
}

func (m BrowserProfile) Validate() error {
	c := newCheck(contextHostBrowser, m)
	if err := c.choice(m.Action, "action", browserProfileActions...); err != nil {
		return err
	}
	if m.StartPage == "" {
		return nil
	}
	if m.Action != "restore" {
		return refuse(c.context, "%q does not fit the action %s", "startPage", quoted(m.Action))
	}
	if err := c.str(m.StartPage, "startPage", singleLine, BrowserURLBytes, false); err != nil {
		return err
	}
	if !ValidStartPage(m.StartPage) {
		return refuse(c.context, "%q is not an http or https URL or about:blank", "startPage")
	}
	return nil
}

// ValidStartPage tells whether s may be a start page. It is one narrow grammar, the same as AviaryKit's
// BrowserStartPage.isValid, with shared test cases: "about:blank", or
// "http://" or "https://" (lowercase), then printable ASCII with no space;
// the host is letters, digits, dots and hyphens, or a bracketed IPv6
// literal; an optional port is 1 to 65535; no user part; every "%" is
// followed by two hex digits.
func ValidStartPage(s string) bool {
	if s == "about:blank" {
		return true
	}
	if len(s) > BrowserURLBytes {
		return false
	}
	rest, ok := strings.CutPrefix(s, "https://")
	if !ok {
		if rest, ok = strings.CutPrefix(s, "http://"); !ok {
			return false
		}
	}
	for i := 0; i < len(rest); i++ {
		if c := rest[i]; c <= ' ' || c >= 0x7f {
			return false
		}
		if rest[i] == '%' && (i+2 >= len(rest) || !isHex(rest[i+1]) || !isHex(rest[i+2])) {
			return false
		}
	}
	authority := rest
	if i := strings.IndexAny(rest, "/?#"); i >= 0 {
		authority = rest[:i]
	}
	host, port := authority, ""
	if strings.HasPrefix(authority, "[") {
		end := strings.IndexByte(authority, ']')
		if end < 2 || !allIn(authority[1:end], "0123456789abcdefABCDEF:.") {
			return false
		}
		host, port = authority[:end+1], authority[end+1:]
		if port != "" && port[0] != ':' {
			return false
		}
	} else if i := strings.IndexByte(authority, ':'); i >= 0 {
		host, port = authority[:i], authority[i:]
	}
	if host == "" || (!strings.HasPrefix(host, "[") &&
		!allIn(host, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")) {
		return false
	}
	if port != "" {
		digits := port[1:]
		if len(digits) == 0 || len(digits) > 5 || !allIn(digits, "0123456789") {
			return false
		}
		n := 0
		for _, c := range digits {
			n = n*10 + int(c-'0')
		}
		if n < 1 || n > 65535 {
			return false
		}
	}
	return true
}

func isHex(c byte) bool {
	return ('0' <= c && c <= '9') || ('a' <= c && c <= 'f') || ('A' <= c && c <= 'F')
}

// allIn tells whether s is not empty and has only bytes of set.
func allIn(s, set string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if strings.IndexByte(set, s[i]) < 0 {
			return false
		}
	}
	return true
}

// Encoding.

// MarshalBrowser returns a browser message as bytes on the wire: one JSON
// frame, and for a BrowserFrame the body frame after it. It validates the
// message and the body first.
func MarshalBrowser(m Message) ([]byte, error) {
	switch m.(type) {
	case GuestBrowser, HostBrowser:
	default:
		return nil, refuse("browser", "%s is not a browser message", quoted(m.Type()))
	}
	out, err := MarshalFrame(m)
	if err != nil {
		return nil, err
	}
	f, ok := m.(BrowserFrame)
	if !ok {
		return out, nil
	}
	if err := validBrowserBody(f.Body, f.Width, f.Height); err != nil {
		return nil, err
	}
	n := len(f.Body)
	out = append(out, byte(n>>24), byte(n>>16), byte(n>>8), byte(n), FrameTypeBrowserBody)
	return append(out, f.Body...), nil
}

// WriteBrowser writes a browser message with one call to w, so a picture is
// never split from its header by another writer.
func WriteBrowser(w io.Writer, m Message) error {
	b, err := MarshalBrowser(m)
	if err != nil {
		return err
	}
	_, err = w.Write(b)
	return err
}

// Decoding.

// DecodeGuestBrowser decodes one guest to host message from a JSON payload.
// A BrowserFrame comes without its body.
func DecodeGuestBrowser(payload []byte) (GuestBrowser, error) {
	typ, members, err := messageObject(payload, contextGuestBrowser)
	if err != nil {
		return nil, err
	}
	var m GuestBrowser
	switch typ {
	case "browserTabs":
		f := newFields(members, typ, "tabs", "agentTarget", "viewed")
		out := BrowserTabs{Tabs: []BrowserTab{}}
		f.objects("tabs", BrowserTabsMax, []string{"id", "title", "url", "loading", "openerId"},
			func(g *fields) {
				out.Tabs = append(out.Tabs, BrowserTab{
					ID: g.string("id"), Title: g.string("title"), URL: g.string("url"),
					Loading: g.boolean("loading"), OpenerID: g.string("openerId"),
				})
			})
		out.AgentTarget, out.Viewed = f.string("agentTarget"), f.string("viewed")
		m, err = out, f.err
	case "browserFrame":
		f := newFields(members, typ, "target", "seq", "width", "height")
		m, err = BrowserFrame{Target: f.string("target"), Seq: f.integer("seq"),
			Width: f.integer("width"), Height: f.integer("height")}, f.err
	case "browserFocus":
		keys, opt := withOptionals(members, []string{"echo", "field", "reason", "dropped"},
			"target", "kind", "autocomplete", "host")
		f := newFields(members, typ, keys...)
		focus := BrowserFocus{Target: f.string("target"), Kind: f.string("kind"),
			Autocomplete: f.string("autocomplete"), Host: f.string("host")}
		if opt["echo"] {
			focus.Echo = f.positive("echo")
		}
		if opt["field"] {
			focus.Field = f.nonEmpty("field")
		}
		if opt["reason"] {
			focus.Reason = f.nonEmpty("reason")
		}
		if opt["dropped"] {
			focus.Dropped = f.trueOnly("dropped")
		}
		m, err = focus, f.err
	case "browserDialog":
		f := newFields(members, typ, "target", "id", "dialogType", "message", "defaultPrompt")
		m, err = BrowserDialog{Target: f.string("target"), ID: f.string("id"),
			DialogType: f.string("dialogType"), Message: f.string("message"),
			DefaultPrompt: f.string("defaultPrompt")}, f.err
	case "browserDownloads":
		f := newFields(members, typ, "items")
		out := BrowserDownloads{Items: []BrowserDownload{}}
		f.objects("items", BrowserDownloadsMax, []string{"id", "name", "bytes", "total", "state"},
			func(g *fields) {
				out.Items = append(out.Items, BrowserDownload{
					ID: g.string("id"), Name: CleanDownloadName(g.string("name")), Bytes: g.integer("bytes"),
					Total: g.integer("total"), State: g.string("state"),
				})
			})
		m, err = out, f.err
	case "browserEvent":
		f := newFields(members, typ, "actor", "method", "target", "url", "detail")
		m, err = BrowserEvent{Actor: f.string("actor"), Method: f.string("method"),
			Target: f.string("target"), URL: f.string("url"), Detail: f.string("detail")}, f.err
		if e, ok := m.(BrowserEvent); ok {
			e.Detail = BrowserEventDetail(e.Method, e.Detail)
			m = e
		}
	case "browserConsole":
		f := newFields(members, typ, "target", "level", "text", "url", "line", "ts")
		m, err = BrowserConsole{Target: f.string("target"), Level: f.string("level"),
			Text: f.string("text"), URL: f.string("url"), Line: f.integer("line"), TS: f.integer("ts")}, f.err
	case "browserFileChooser":
		f := newFields(members, typ, "target", "id", "multiple", "accept")
		m, err = BrowserFileChooser{Target: f.string("target"), ID: f.string("id"),
			Multiple: f.boolean("multiple"), Accept: f.string("accept")}, f.err
	case "browserAuth":
		f := newFields(members, typ, "target", "id", "host", "realm", "scheme")
		m, err = BrowserAuth{Target: f.string("target"), ID: f.string("id"), Host: f.string("host"),
			Realm: f.string("realm"), Scheme: f.string("scheme")}, f.err
	case "browserSelection":
		f := newFields(members, typ, "target", "text")
		m, err = BrowserSelection{Target: f.string("target"), Text: f.string("text")}, f.err
	case "browserLockState":
		f := newFields(members, typ, "held", "epoch", "reason")
		m, err = BrowserLockState{Held: f.boolean("held"), Epoch: f.integer("epoch"),
			Reason: f.string("reason")}, f.err
	default:
		return nil, unknownType(typ, contextGuestBrowser)
	}
	if err != nil {
		return nil, err
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

// DecodeHostBrowser decodes one host to guest message from a JSON payload.
func DecodeHostBrowser(payload []byte) (HostBrowser, error) {
	typ, members, err := messageObject(payload, contextHostBrowser)
	if err != nil {
		return nil, err
	}
	var m HostBrowser
	switch typ {
	case "browserWatch":
		keys, has := withOptionals(members, []string{"viewWidth", "viewHeight", "scale"},
			"target", "maxWidth", "maxHeight")
		if len(has) != 0 && len(has) != 3 {
			return nil, refuse(typ, "%q, %q and %q come together", "viewWidth", "viewHeight", "scale")
		}
		f := newFields(members, typ, keys...)
		watch := BrowserWatch{Target: f.string("target"), MaxWidth: f.integer("maxWidth"),
			MaxHeight: f.integer("maxHeight")}
		if len(has) == 3 {
			watch.ViewWidth = f.positive("viewWidth")
			watch.ViewHeight = f.positive("viewHeight")
			watch.Scale = f.positive("scale")
		}
		m, err = watch, f.err
	case "browserInput":
		m, err = decodeBrowserInput(members, typ)
	case "browserAction":
		keys, n := withOptional(members, "n", "kind", "target", "url", "downloadId")
		f := newFields(members, typ, keys...)
		action := BrowserAction{Kind: f.string("kind"), Target: f.string("target"),
			URL: f.string("url"), DownloadID: f.string("downloadId")}
		if n {
			action.N = f.positive("n")
		}
		m, err = action, f.err
	case "browserDialogAnswer":
		f := newFields(members, typ, "id", "accept", "promptText")
		m, err = BrowserDialogAnswer{ID: f.string("id"), Accept: f.boolean("accept"),
			PromptText: f.string("promptText")}, f.err
	case "browserLock":
		f := newFields(members, typ, "held", "epoch")
		m, err = BrowserLock{Held: f.boolean("held"), Epoch: f.integer("epoch")}, f.err
	case "browserProfile":
		keys, start := withOptional(members, "startPage", "action")
		f := newFields(members, typ, keys...)
		profile := BrowserProfile{Action: f.string("action")}
		if start {
			profile.StartPage = f.nonEmpty("startPage")
			// a start page this grammar refuses never ends the
			// channel (that would block the profile restore and the run's
			// sign-ins); the first tab is blank instead.
			if f.err == nil && profile.Action == "restore" && !ValidStartPage(profile.StartPage) {
				profile.StartPage = "about:blank"
			}
		}
		m, err = profile, f.err
	case "browserFileChooserAnswer":
		f := newFields(members, typ, "id", "cancel", "paths")
		m, err = BrowserFileChooserAnswer{ID: f.string("id"), Cancel: f.boolean("cancel"),
			Paths: f.strings("paths", BrowserChooserPathsMax)}, f.err
	case "browserAuthAnswer":
		f := newFields(members, typ, "id", "cancel", "user", "password")
		m, err = BrowserAuthAnswer{ID: f.string("id"), Cancel: f.boolean("cancel"),
			User: f.string("user"), Password: f.string("password")}, f.err
	default:
		return nil, unknownType(typ, contextHostBrowser)
	}
	if err != nil {
		return nil, err
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

// decodeBrowserInput reads the members of the kind the message names. A
// kind that is missing, not a string or unknown is refused.
func decodeBrowserInput(members map[string]value, typ string) (BrowserInput, error) {
	k, ok := members["kind"]
	if !ok {
		return BrowserInput{}, refuse(typ, "missing field %q", "kind")
	}
	if k.kind != kindString {
		return BrowserInput{}, refuse(typ, "%q is %s, not a string", "kind", k.kind)
	}
	keys, ok := browserInputKeys[k.s]
	if !ok {
		return BrowserInput{}, refuse(typ, "%q is %s, not one of %s", "kind", quoted(k.s),
			strings.Join(browserInputKinds, ", "))
	}
	keys, opt := withOptionals(members, []string{"n", "field", "secret"}, keys...)
	f := newFields(members, typ, keys...)
	m := BrowserInput{Target: f.string("target"), Kind: f.string("kind")}
	if opt["n"] {
		m.N = f.positive("n")
	}
	if opt["field"] {
		m.Field = f.nonEmpty("field")
	}
	if opt["secret"] {
		m.Secret = f.trueOnly("secret")
	}
	for _, key := range keys {
		switch key {
		case "event":
			m.Event = f.string(key)
		case "x":
			m.X = f.integer(key)
		case "y":
			m.Y = f.integer(key)
		case "button":
			m.Button = f.string(key)
		case "clickCount":
			m.ClickCount = f.integer(key)
		case "deltaX":
			m.DeltaX = f.integer(key)
		case "deltaY":
			m.DeltaY = f.integer(key)
		case "key":
			m.Key = f.string(key)
		case "code":
			m.Code = f.string(key)
		case "text":
			m.Text = f.string(key)
		case "keyCode":
			m.KeyCode = f.integer(key)
		case "modifiers":
			m.Modifiers = f.integer(key)
		}
	}
	return m, f.err
}

// withOptional is keys, and the optional member when members has it (
// an older peer leaves "n" and "echo" out).
func withOptional(members map[string]value, optional string, keys ...string) ([]string, bool) {
	all := slices.Clone(keys)
	if _, ok := members[optional]; ok {
		return append(all, optional), true
	}
	return all, false
}

// withOptionals is keys, and each optional member members has, with the
// set of those present.
func withOptionals(members map[string]value, optional []string, keys ...string) ([]string, map[string]bool) {
	all := slices.Clone(keys)
	present := map[string]bool{}
	for _, o := range optional {
		if _, ok := members[o]; ok {
			all = append(all, o)
			present[o] = true
		}
	}
	return all, present
}

// nonEmpty reads an optional string that is present only when set: ""
// on the wire is refused, so each value has one form.
func (f *fields) nonEmpty(key string) string {
	s := f.string(key)
	if f.err == nil && s == "" {
		f.err = refuse(f.context, "%q is empty; leave it out instead", key)
	}
	return s
}

// trueOnly reads an optional boolean that is present only when true.
func (f *fields) trueOnly(key string) bool {
	v := f.boolean(key)
	if f.err == nil && !v {
		f.err = refuse(f.context, "%q is false; leave it out instead", key)
	}
	return v
}

// positive reads an optional number that is present only when set: 0 or
// less on the wire is refused, so each value has one form.
func (f *fields) positive(key string) int64 {
	n := f.integer(key)
	if f.err == nil && n < 1 {
		f.err = refuse(f.context, "%q is %d, not 1 or more", key, n)
	}
	return n
}

// BrowserReader reads the messages of one direction of PortBrowser from a
// stream. After an error it returns that error for every later call: the
// stream can no longer be trusted and the channel is closed.
type BrowserReader struct {
	r     io.Reader
	guest bool // reads guest to host messages
	err   error
}

// NewHostBrowserReader reads host to guest messages: the guest's side.
func NewHostBrowserReader(r io.Reader) *BrowserReader {
	return &BrowserReader{r: r}
}

// NewGuestBrowserReader reads guest to host messages, a BrowserFrame with
// its body.
func NewGuestBrowserReader(r io.Reader) *BrowserReader {
	return &BrowserReader{r: r, guest: true}
}

// Read returns the next message. It returns io.EOF when the stream ends
// between two messages.
func (b *BrowserReader) Read() (Message, error) {
	if b.err != nil {
		return nil, b.err
	}
	m, err := b.read()
	if err != nil {
		b.err = err
		return nil, err
	}
	return m, nil
}

func (b *BrowserReader) read() (Message, error) {
	payload, err := b.frame(false)
	if err != nil {
		return nil, err
	}
	if !b.guest {
		return DecodeHostBrowser(payload)
	}
	m, err := DecodeGuestBrowser(payload)
	if err != nil {
		return nil, err
	}
	f, ok := m.(BrowserFrame)
	if !ok {
		return m, nil
	}
	body, err := b.frame(true)
	if errors.Is(err, io.EOF) {
		return nil, frameCutShort(0)
	}
	if err != nil {
		return nil, err
	}
	if err := validBrowserBody(body, f.Width, f.Height); err != nil {
		return nil, err
	}
	f.Body = body
	return f, nil
}

// frame reads one frame: a body frame when body is true, else a JSON frame.
// The type and the length are checked before any payload memory is
// reserved.
func (b *BrowserReader) frame(body bool) ([]byte, error) {
	var h [HeaderLength]byte
	n, err := io.ReadFull(b.r, h[:])
	switch {
	case errors.Is(err, io.EOF) && n == 0:
		return nil, io.EOF
	case errors.Is(err, io.ErrUnexpectedEOF):
		return nil, frameCutShort(n)
	case err != nil:
		return nil, err
	}
	length := uint64(h[0])<<24 | uint64(h[1])<<16 | uint64(h[2])<<8 | uint64(h[3])
	switch {
	case body && h[4] == FrameTypeJSON:
		return nil, &FrameError{Detail: "a browserFrame without its body"}
	case !body && h[4] == FrameTypeBrowserBody && b.guest:
		return nil, &FrameError{Detail: "a browser body without a browserFrame"}
	case h[4] != FrameTypeJSON && (h[4] != FrameTypeBrowserBody || !b.guest):
		return nil, unknownFrameType(h[4])
	}
	limit := uint64(MaxPayload)
	if body {
		limit = BrowserBodyBytes
	}
	if length > limit {
		return nil, &FrameError{Detail: fmt.Sprintf(
			"the payload is %d bytes, more than the limit of %d", length, limit)}
	}
	// The buffer grows as bytes arrive, so a header alone reserves nothing.
	var buf bytes.Buffer
	m, err := io.CopyN(&buf, b.r, int64(length))
	switch {
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return nil, frameCutShort(HeaderLength + int(m))
	case err != nil:
		return nil, err
	}
	return buf.Bytes(), nil
}
