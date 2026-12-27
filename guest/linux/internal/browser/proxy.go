package browser

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/websocket"
)

// AgentAddress is the agent's only endpoint.
const AgentAddress = "127.0.0.1:9222"

// BrowserPath is the path of the WebSocket on the agent endpoint.
const BrowserPath = "/devtools/browser/aviary"

// deniedMethods are agent commands the proxy refuses: they would undo what
// the proxy set once per browser, stop the browser behind the
// person's back, or open a way to Chromium other than this proxy.
// The list.
var deniedMethods = map[string]bool{
	"Browser.close":                 true,
	"Browser.crash":                 true,
	"Browser.crashGpuProcess":       true,
	"Browser.setDownloadBehavior":   true,
	"Page.setDownloadBehavior":      true,
	"Browser.grantPermissions":      true,
	"Browser.setPermission":         true,
	"Browser.resetPermissions":      true,
	"Browser.executeBrowserCommand": true,
	"Target.exposeDevToolsProtocol": true,
	"Target.sendMessageToTarget":    true, // non-flat sessions
	"Target.attachToBrowserTarget":  true,
	"Target.createBrowserContext":   true, // the permission and download rules hold in the default context only
	"Target.setRemoteLocations":     true,
	"Tethering.bind":                true,
	"Tethering.unbind":              true,
}

var errDenied = &CDPError{Code: -32000, Message: "Aviary does not allow this method."}
var errNoSession = &CDPError{Code: -32001, Message: "Session with given id not found."}

// agentMessage is one parsed command of an agent.
type agentMessage struct {
	id        int64
	method    string
	params    json.RawMessage
	sessionID string
	// staged are the folders of the staged copies of a
	// DOM.setFileInputFiles.
	staged []string
}

// parseAgent parses an agent's command. Anything but a JSON object with an
// integer id, a method and an object or no params is malformed.
func parseAgent(raw []byte) (agentMessage, error) {
	if err := strictJSON(raw); err != nil {
		return agentMessage{}, err
	}
	var m struct {
		ID        json.RawMessage `json:"id"`
		Method    *string         `json:"method"`
		Params    json.RawMessage `json:"params"`
		SessionID *string         `json:"sessionId"`
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	if err := d.Decode(&m); err != nil {
		return agentMessage{}, err
	}
	if d.More() {
		return agentMessage{}, errors.New("more than one JSON value")
	}
	id, ok := parseID(m.ID)
	switch {
	case !ok:
		return agentMessage{}, errors.New("no integer id")
	case m.Method == nil || *m.Method == "" || len(*m.Method) > 256:
		return agentMessage{}, errors.New("no method")
	}
	params := m.Params
	if len(params) == 0 || string(params) == "null" {
		params = json.RawMessage("{}")
	} else if params[0] != '{' {
		return agentMessage{}, errors.New("params is not an object")
	}
	out := agentMessage{id: id, method: *m.Method, params: params}
	if m.SessionID != nil {
		out.sessionID = *m.SessionID
	}
	return out, nil
}

// client is one connection of the agent.
type client struct {
	q         chan []byte
	closed    chan struct{}
	closeOnce sync.Once
	conn      io.Closer
	qBytes    atomic.Int64 // bytes in q
	// Under Browser.mu:
	discover   bool
	autoAttach bool
	heldN      int // held commands
	heldBytes  int // bytes of their params
}

func newClient(conn io.Closer) *client {
	return &client{q: make(chan []byte, AgentQueue), closed: make(chan struct{}), conn: conn}
}

// send queues a message; a full queue closes the client.
func (c *client) send(m []byte) {
	if c.isClosed() {
		return
	}
	if c.qBytes.Add(int64(len(m))) > AgentQueueBytes {
		c.close()
		return
	}
	select {
	case c.q <- m:
	default:
		c.close()
	}
}

// took tells the client a queued message left.
func (c *client) took(m []byte) { c.qBytes.Add(-int64(len(m))) }

func (c *client) reply(id int64, result json.RawMessage, err *CDPError) {
	out := struct {
		ID     int64           `json:"id"`
		Result json.RawMessage `json:"result,omitempty"`
		Error  *CDPError       `json:"error,omitempty"`
	}{ID: id, Result: result, Error: err}
	if err == nil && len(result) == 0 {
		out.Result = json.RawMessage("{}")
	}
	c.send(mustJSON(out))
}

func (c *client) close() {
	c.closeOnce.Do(func() {
		close(c.closed)
		if c.conn != nil {
			_ = c.conn.Close()
		}
	})
}

func (c *client) isClosed() bool {
	select {
	case <-c.closed:
		return true
	default:
		return false
	}
}

// fromAgent handles one command of an agent. It returns false when the
// command is malformed: then only this agent's connection closes.
func (b *Browser) fromAgent(c *client, raw []byte) bool {
	m, err := parseAgent(raw)
	if err != nil {
		b.logf("agent: malformed message; connection closed")
		return false
	}
	if m.method == "DOM.setFileInputFiles" && !b.stageAgentFiles(c, &m) {
		return true
	}
	b.mu.Lock()
	out := b.out
	b.agentMessageLocked(c, m)
	b.mu.Unlock()
	if out != nil {
		out.waitRoom()
	}
	return true
}

func (b *Browser) agentMessageLocked(c *client, m agentMessage) {
	if m.sessionID != "" {
		if s := b.sessions[m.sessionID]; s == nil || !s.owners[c] {
			c.reply(m.id, nil, errNoSession)
			return
		}
	}
	switch m.method {
	case "Target.detachFromTarget":
		// Only by session id, and only a session of this client.
		sid := stringParam(m.params, "sessionId")
		if s := b.sessions[sid]; s == nil || !s.owners[c] {
			c.reply(m.id, nil, errNoSession)
			return
		}
	case "Target.setDiscoverTargets":
		if m.sessionID == "" {
			// The browser session is shared: the proxy keeps discovery on
			// and gives target events only to the clients that ask.
			var p struct {
				Discover bool `json:"discover"`
			}
			_ = json.Unmarshal(m.params, &p)
			c.discover = p.Discover
			c.reply(m.id, nil, nil)
			if p.Discover {
				for _, t := range b.tabs.all {
					c.send(mustJSON(map[string]any{"method": "Target.targetCreated",
						"params": map[string]json.RawMessage{"targetInfo": t.raw}}))
				}
			}
			return
		}
	}
	m = noWait(m)
	if err := b.refusalLocked(m); err != nil {
		c.reply(m.id, nil, err)
		return
	}
	// The lock comes first: a held answer to a chooser, sign-in request or
	// dialog wins nothing until it is released.
	if b.locked && held(m.method, m.params) {
		b.holdLocked(c, m)
		return
	}
	// A chooser, sign-in request or dialog the person answered first gets
	// "already answered".
	if b.agentPromptLocked(c, m) {
		return
	}
	if m.method == "Target.createTarget" {
		b.makeRoomLocked()
	}
	b.forwardLocked(c, m)
}

// dropClient forgets an agent connection: its sessions that no other
// client shares are detached, its held commands dropped.
func (b *Browser) dropClient(c *client) {
	c.close()
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.clients, c)
	b.dropHeldLocked(c)
	for sid, s := range b.sessions {
		if !s.owners[c] {
			continue
		}
		delete(s.owners, c)
		if len(s.owners) == 0 && !s.own {
			delete(b.sessions, sid)
			b.callLocked("Target.detachFromTarget", map[string]any{"sessionId": sid}, "", nil)
		}
	}
	for _, p := range b.pending {
		if p.c == c {
			p.c = nil // the answer is dropped
		}
	}
	if b.running {
		// What the agent could change at browser level comes back: the download path and the denied permissions.
		b.policyLocked()
		// The browser session's auto-attach is shared too: it goes off
		// when the last agent that set it leaves (chrome-devtools-mcp
		// sets it on connect).
		if c.autoAttach && !b.anyAutoAttachLocked(nil) {
			b.callLocked("Target.setAutoAttach", map[string]any{
				"autoAttach": false, "waitForDebuggerOnStart": false, "flatten": true,
			}, "", nil)
		}
	}
}

// anyAutoAttachLocked reports whether a client other than except has the
// browser-level auto-attach on.
func (b *Browser) anyAutoAttachLocked(except *client) bool {
	for o := range b.clients {
		if o != except && o.autoAttach {
			return true
		}
	}
	return false
}

// ServeAgent serves the agent endpoint on l until ctx ends. allowed tells
// whether the VM has a live run; before and after it every request is
// refused.
func (b *Browser) ServeAgent(ctx context.Context, l net.Listener, allowed func() bool) error {
	srv := &http.Server{Handler: b.Handler(allowed), ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		_ = srv.Close()
	}()
	err := srv.Serve(l)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// loopbackHost reports whether a Host header names the loopback, so a page
// that rebinds a DNS name to 127.0.0.1 is refused.
func loopbackHost(host string) bool {
	h := host
	if x, _, err := net.SplitHostPort(host); err == nil {
		h = x
	}
	h = strings.Trim(h, "[]")
	if h == "localhost" {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

func loopbackPeer(addr string) bool {
	h, _, err := net.SplitHostPort(addr)
	if err != nil {
		return false
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

// Handler is the agent endpoint: /json/version, /json/list and the
// WebSocket. A peer that is not the loopback, a Host that is not the
// loopback, and any request with an Origin (a web page, Chromium's own
// pages among them) are refused.
func (b *Browser) Handler(allowed func() bool) http.Handler {
	ws := websocket.Server{
		Handshake: func(*websocket.Config, *http.Request) error { return nil },
		Handler:   b.serveSocket,
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case !loopbackPeer(r.RemoteAddr), !loopbackHost(r.Host), r.Header.Get("Origin") != "":
			http.Error(w, "refused", http.StatusForbidden)
			return
		case allowed != nil && !allowed():
			http.Error(w, "the browser is for a run", http.StatusServiceUnavailable)
			return
		case r.Method != http.MethodGet:
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		case b.isOff():
			http.Error(w, OffMessage, http.StatusServiceUnavailable)
			return
		case !b.waitProfile(r.Context()):
			http.Error(w, "the browser is not ready", http.StatusServiceUnavailable)
			return
		case b.isOff():
			http.Error(w, OffMessage, http.StatusServiceUnavailable)
			return
		}
		switch r.URL.Path {
		case "/json/version":
			b.serveVersion(w, r)
		case "/json", "/json/list":
			b.serveList(w, r)
		case BrowserPath:
			if err := b.Start(r.Context()); err != nil {
				b.logf("start: %v", err)
				http.Error(w, "the browser did not start", http.StatusServiceUnavailable)
				return
			}
			ws.ServeHTTP(w, r)
		default:
			http.NotFound(w, r)
		}
	})
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json; charset=UTF-8")
	_ = json.NewEncoder(w).Encode(v)
}

func (b *Browser) serveVersion(w http.ResponseWriter, r *http.Request) {
	if err := b.Start(r.Context()); err != nil {
		b.logf("start: %v", err)
		http.Error(w, "the browser did not start", http.StatusServiceUnavailable)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	raw, err := b.call(ctx, "Browser.getVersion", map[string]any{}, "")
	if err != nil {
		http.Error(w, "the browser did not answer", http.StatusServiceUnavailable)
		return
	}
	var v struct {
		ProtocolVersion string `json:"protocolVersion"`
		Product         string `json:"product"`
		UserAgent       string `json:"userAgent"`
		JsVersion       string `json:"jsVersion"`
		Revision        string `json:"revision"`
	}
	_ = json.Unmarshal(raw, &v)
	writeJSON(w, map[string]string{
		"Browser":              v.Product,
		"Protocol-Version":     v.ProtocolVersion,
		"User-Agent":           v.UserAgent,
		"V8-Version":           v.JsVersion,
		"WebKit-Version":       v.Revision,
		"webSocketDebuggerUrl": "ws://" + r.Host + BrowserPath,
	})
}

// serveList lists the page targets. No page has a
// webSocketDebuggerUrl, since the browser WebSocket is the only one.
func (b *Browser) serveList(w http.ResponseWriter, r *http.Request) {
	if err := b.Start(r.Context()); err != nil {
		http.Error(w, "the browser did not start", http.StatusServiceUnavailable)
		return
	}
	b.mu.Lock()
	list := []map[string]string{}
	for _, t := range b.tabs.pages() {
		list = append(list, map[string]string{"id": t.ID, "type": "page", "title": t.Title, "url": t.URL})
	}
	b.mu.Unlock()
	writeJSON(w, list)
}

// serveSocket serves one agent WebSocket.
func (b *Browser) serveSocket(ws *websocket.Conn) {
	ws.MaxPayloadBytes = AgentMessageBytes
	c := newClient(ws)
	b.mu.Lock()
	if !b.running || b.closingAgents > 0 || len(b.clients) >= AgentConnections {
		b.mu.Unlock()
		b.logf("agent: connection refused (browser stopped or %d connections)", AgentConnections)
		_ = ws.Close()
		return
	}
	b.clients[c] = true
	b.mu.Unlock()
	defer b.dropClient(c)
	go func() {
		for {
			select {
			case m := <-c.q:
				c.took(m)
				if err := websocket.Message.Send(ws, string(m)); err != nil {
					c.close()
					return
				}
			case <-c.closed:
				return
			}
		}
	}()
	for {
		var raw []byte
		if err := websocket.Message.Receive(ws, &raw); err != nil {
			return
		}
		if !b.fromAgent(c, raw) {
			return
		}
	}
}
