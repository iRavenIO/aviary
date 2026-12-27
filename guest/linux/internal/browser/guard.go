package browser

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strings"
)

// Limits of one agent. The numbers.
const (
	// AgentQueueBytes is how many bytes may wait for an agent that does
	// not read; more closes its connection.
	AgentQueueBytes = 64 << 20
	// HeldPerClient is how many commands of one agent the lock may hold;
	// more fail at once with errHeldFull.
	HeldPerClient = 1000
	// HeldBytesPerClient is how many bytes of params the lock may hold for
	// one agent connection; more fails the command and closes the
	// connection. 8 MiB.
	HeldBytesPerClient = 8 << 20
	// AgentConnections is how many agent WebSockets may be open at once.
	AgentConnections = 16
	// jsonDepth is the deepest nesting an agent message may have.
	jsonDepth = 1000
)

var errHeldFull = &CDPError{Code: -32000, Message: "Too many commands wait for the person. Try again later."}

// strictJSON refuses a JSON text with two keys in one object that are equal
// or differ only in case. Go's decoder matches keys without
// case and takes the last; Chromium matches them exactly. With this check
// every key the proxy reads is the key Chromium reads.
func strictJSON(raw []byte) error {
	type level struct {
		obj     bool
		wantKey bool
		keys    map[string]bool
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var stack []*level
	for {
		tok, err := d.Token()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		var top *level
		if len(stack) > 0 {
			top = stack[len(stack)-1]
		}
		if top != nil && top.obj && top.wantKey {
			if tok == json.Delim('}') {
				stack = stack[:len(stack)-1]
				continue
			}
			k, ok := tok.(string)
			if !ok {
				return errors.New("a key that is not a string")
			}
			// Upper then lower folds the special cases Go's decoder folds
			// too (the Kelvin sign, the long s).
			f := strings.ToLower(strings.ToUpper(k))
			if top.keys[f] {
				return errors.New("a key twice, or in two cases")
			}
			top.keys[f] = true
			top.wantKey = false
			continue
		}
		if top != nil && top.obj {
			top.wantKey = true
		}
		switch tok {
		case json.Delim('{'):
			stack = append(stack, &level{obj: true, wantKey: true, keys: map[string]bool{}})
		case json.Delim('['):
			stack = append(stack, &level{})
		case json.Delim(']'):
			stack = stack[:len(stack)-1]
		}
		if len(stack) > jsonDepth {
			return errors.New("too deep")
		}
	}
}

// exactParams reads the top-level keys of params exactly.
func exactParams(params json.RawMessage) map[string]json.RawMessage {
	var p map[string]json.RawMessage
	_ = json.Unmarshal(params, &p)
	return p
}

// flatOnly are the methods that make sessions; the agent may make flat
// ones only, so every command it sends is one the proxy reads.
var flatOnly = map[string]bool{
	"Target.attachToTarget":    true,
	"Target.setAutoAttach":     true,
	"Target.autoAttachRelated": true,
}

// refusalLocked returns the error an agent command gets instead of going to
// Chromium, or nil. b.mu is held.
func (b *Browser) refusalLocked(m agentMessage) *CDPError {
	p := exactParams(m.params)
	switch {
	case deniedMethods[m.method], strings.HasPrefix(m.method, "Tethering."):
		return errDenied
	case m.method == "Input.dispatchDragEvent" && dragHasFiles(p["data"]):
		// Dropped files would reach the page from any path the user browser
		// reads, around the checks of DOM.setFileInputFiles.
		// Text and other drag data pass.
		return errDragFiles
	case flatOnly[m.method] && string(p["flatten"]) != "true":
		return errDenied
	case m.sessionID == "" && strings.HasPrefix(m.method, "Fetch."):
		// Browser-level interception would outlive the agent and pause the
		// person's pages. A page session's ends with it.
		return errDenied
	case m.sessionID == "" && m.method == "Target.setAutoAttach" && string(p["waitForDebuggerOnStart"]) == "true":
		return errDenied
	}
	return nil
}

// noWait sends every agent Target.setAutoAttach and Target.autoAttachRelated,
// at browser and at session level, to Chromium with waitForDebuggerOnStart
// false, so no target ever waits for the agent. A wait
// would pause the person's popups and frames until the agent resumed them,
// and under the lock the resume is held. Puppeteer (chrome-devtools-mcp)
// asks for the wait and fails on a refusal, so the proxy drops it instead;
// Puppeteer's Runtime.runIfWaitingForDebugger is then a no-op. Flatten is
// still required (flatOnly), and the browser-level case in refusalLocked
// stays as a second guard.
func noWait(m agentMessage) agentMessage {
	if m.method != "Target.setAutoAttach" && m.method != "Target.autoAttachRelated" {
		return m
	}
	p := exactParams(m.params)
	if _, ok := p["waitForDebuggerOnStart"]; !ok {
		return m
	}
	p["waitForDebuggerOnStart"] = json.RawMessage("false")
	raw, err := json.Marshal(p)
	if err != nil {
		return m
	}
	m.params = raw
	return m
}

// errDragFiles refuses an agent's drag that carries files.
var errDragFiles = &CDPError{Code: -32000, Message: "dragging files is not allowed; use DOM.setFileInputFiles"}

// dragHasFiles reports whether a DragData holds files: a files list that is
// not empty, or an item of a file kind or with a file URL.
func dragHasFiles(raw json.RawMessage) bool {
	var d struct {
		Files []json.RawMessage `json:"files"`
		Items []struct {
			MimeType string `json:"mimeType"`
			Data     string `json:"data"`
		} `json:"items"`
	}
	if len(raw) == 0 {
		return false
	}
	if json.Unmarshal(raw, &d) != nil {
		return true
	}
	if len(d.Files) > 0 {
		return true
	}
	for _, it := range d.Items {
		mime := strings.ToLower(strings.TrimSpace(it.MimeType))
		if mime == "files" || mime == "text/uri-list" && strings.Contains(strings.ToLower(it.Data), "file:") {
			return true
		}
	}
	return false
}
