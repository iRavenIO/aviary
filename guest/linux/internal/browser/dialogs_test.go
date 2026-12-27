package browser

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// promptRoots makes a project folder and a download folder, each with a
// regular file, and an outside folder with a secret.
func promptRoots(t *testing.T) (project, downloads, outside string) {
	project, downloads, outside = realTemp(t), realTemp(t), realTemp(t)
	for _, p := range []string{filepath.Join(project, "a.txt"), filepath.Join(downloads, "b.pdf"),
		filepath.Join(outside, "secret")} {
		if err := os.WriteFile(p, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(project, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(project, "sub", "c.txt"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	return project, downloads, outside
}

// Security: a chooser path outside the two folders, through a link,
// with "..", not clean, a folder itself or not a regular file is refused.
func TestChooserPathRefused(t *testing.T) {
	project, downloads, outside := promptRoots(t)
	roots := []string{downloads, project}
	if err := os.Symlink(filepath.Join(outside, "secret"), filepath.Join(project, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(project, "dirlink")); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(filepath.Join(project, "fifo"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, ok := range []string{filepath.Join(project, "a.txt"), filepath.Join(project, "sub", "c.txt"),
		filepath.Join(downloads, "b.pdf")} {
		if err := chooserPath(ok, roots); err != nil {
			t.Errorf("%s refused: %v", ok, err)
		}
	}
	for name, p := range map[string]string{
		"outside":       filepath.Join(outside, "secret"),
		"file link":     filepath.Join(project, "link"),
		"folder link":   filepath.Join(project, "dirlink", "secret"),
		"dot dot":       project + "/sub/../../" + filepath.Base(outside) + "/secret",
		"not clean":     project + "//a.txt",
		"relative":      "a.txt",
		"the root":      project,
		"a folder":      filepath.Join(project, "sub"),
		"a fifo":        filepath.Join(project, "fifo"),
		"prefix only":   project + "x/a.txt",
		"etc":           "/etc/passwd",
		"missing":       filepath.Join(project, "none"),
		"root is empty": "/a.txt",
	} {
		if err := chooserPath(p, roots); err == nil {
			t.Errorf("%s: %s taken", name, p)
		}
	}
	if err := chooserPath("/a.txt", []string{""}); err == nil {
		t.Error("an empty root took a path")
	}
}

// Security: a link in the root's own path is refused too.
func TestChooserPathRootThroughLink(t *testing.T) {
	project, _, _ := promptRoots(t)
	base := realTemp(t)
	link := filepath.Join(base, "project")
	if err := os.Symlink(project, link); err != nil {
		t.Fatal(err)
	}
	if err := chooserPath(filepath.Join(link, "a.txt"), []string{link}); err == nil {
		t.Fatal("a root through a link was taken")
	}
}

// promptBrowser is a test browser with page P1 watched by the host, the
// proxy's session on it, and the project and download folders.
func promptBrowser(t *testing.T) (*Browser, *fakeChrome, *hostSide, string, string, *logLines) {
	project, downloads, _ := promptRoots(t)
	f := newFakeChrome(t)
	logs := &logLines{}
	b := New(Config{Launch: f.launch, Clock: &fakeClock{}, DownloadDir: downloads, Logf: logs.add,
		UploadDir: filepath.Join(realTemp(t), "uploads"), UploadOwner: func() (int, int, error) { return -1, -1, nil }})
	t.Cleanup(b.Stop)
	b.profileDone()
	b.SetRun(RunHooks{Project: func() (string, int, int, bool) { return project, -1, -1, true }})
	if err := b.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	f.event("Target.targetCreated", map[string]any{"targetInfo": pageInfo("P1", "https://a.example/")}, "")
	b.sync(t)
	h := connectHost(t, b)
	h.send(proto.BrowserWatch{Target: "P1", MaxWidth: 640, MaxHeight: 400})
	f.waitMethod("Page.startScreencast")
	b.sync(t)
	b.mu.Lock()
	sid := b.own["P1"]
	b.mu.Unlock()
	f.waitFor(func(c command) bool { return c.Method == "Fetch.enable" && c.SessionID == sid })
	return b, f, h, project, sid, logs
}

type logLines struct {
	mu    sync.Mutex
	lines []string
}

func (l *logLines) add(format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, fmt.Sprintf(format, args...))
}

func (l *logLines) all() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Join(l.lines, "\n")
}

// agentOn attaches an agent to P1 and returns it with its session.
func agentOn(t *testing.T, b *Browser) (*testClient, string) {
	agent := b.testClient(t)
	agent.send(map[string]any{"id": 1, "method": "Target.attachToTarget", "params": map[string]any{"targetId": "P1", "flatten": true}})
	var r struct {
		SessionID string `json:"sessionId"`
	}
	_ = json.Unmarshal(agent.answer()["result"], &r)
	if r.SessionID == "" {
		t.Fatal("no agent session")
	}
	return agent, r.SessionID
}

func TestInterceptionIsAuthOnly(t *testing.T) {
	_, f, _, _, sid, _ := promptBrowser(t)
	c := f.waitFor(func(c command) bool { return c.Method == "Fetch.enable" && c.SessionID == sid })
	if !contains(c.Params, `"patterns":[]`) || !contains(c.Params, `"handleAuthRequests":true`) {
		t.Fatalf("Fetch.enable %s", c.Params)
	}
	f.waitFor(func(c command) bool { return c.Method == "Page.setInterceptFileChooserDialog" && c.SessionID == sid })
}

// Security: the person's chooser answer with a link is refused and
// the chooser stays open; a good answer sets the files; a second answer
// and the agent's later answer get "already answered".
func TestChooserPersonFirst(t *testing.T) {
	b, f, h, project, sid, _ := promptBrowser(t)
	f.setAnswer(func(c command) (any, bool) {
		if c.Method == "DOM.describeNode" {
			return map[string]any{"node": map[string]any{"attributes": []string{"type", "file", "accept", "image/*\n"}}}, true
		}
		return nil, false
	})
	f.event("Page.fileChooserOpened", map[string]any{"frameId": "P1", "mode": "selectSingle", "backendNodeId": 7}, sid)
	fc := h.next("browserFileChooser").(proto.BrowserFileChooser)
	if fc.Target != "P1" || fc.Multiple || fc.Accept != "image/*" {
		t.Fatalf("chooser %+v", fc)
	}
	if err := os.Symlink("/etc/passwd", filepath.Join(project, "pw")); err != nil {
		t.Fatal(err)
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: fc.ID, Paths: []string{filepath.Join(project, "pw")}}); err == nil {
		t.Fatal("a link was taken")
	}
	// the refused answer leaves the chooser answerable; the host
	// hears of it again.
	if again := h.next("browserFileChooser").(proto.BrowserFileChooser); again.ID != fc.ID {
		t.Fatalf("chooser again %+v", again)
	}
	two := []string{filepath.Join(project, "a.txt"), filepath.Join(project, "sub", "c.txt")}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: fc.ID, Paths: two}); err == nil {
		t.Fatal("two files for a single chooser")
	}
	if f.has("DOM.setFileInputFiles") {
		t.Fatal("files set after a refused answer")
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: fc.ID, Paths: two[:1]}); err != nil {
		t.Fatal(err)
	}
	set := f.waitMethod("DOM.setFileInputFiles")
	if set.SessionID != sid || !contains(set.Params, `"backendNodeId":7`) || !contains(set.Params, "a.txt") ||
		contains(set.Params, project) || !contains(set.Params, b.cfg.UploadDir) {
		t.Fatalf("set %+v", set)
	}
	err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: fc.ID, Cancel: true, Paths: []string{}})
	if !errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("second answer: %v", err)
	}
	agent, asid := agentOn(t, b)
	agent.send(map[string]any{"id": 2, "method": "DOM.setFileInputFiles", "sessionId": asid,
		"params": map[string]any{"files": []string{filepath.Join(project, "a.txt")}, "backendNodeId": 7}})
	if a := agent.answer(); !contains(a["error"], "already answered") {
		t.Fatalf("agent got %s", a)
	}
}

// The agent answers first: the person's answer gets "already answered".
func TestChooserAgentFirst(t *testing.T) {
	b, f, h, project, sid, _ := promptBrowser(t)
	f.event("Page.fileChooserOpened", map[string]any{"frameId": "P1", "mode": "selectMultiple", "backendNodeId": 9}, sid)
	fc := h.next("browserFileChooser").(proto.BrowserFileChooser)
	if !fc.Multiple {
		t.Fatalf("chooser %+v", fc)
	}
	agent, asid := agentOn(t, b)
	agent.send(map[string]any{"id": 2, "method": "DOM.setFileInputFiles", "sessionId": asid,
		"params": map[string]any{"files": []string{filepath.Join(project, "a.txt")}, "backendNodeId": 9}})
	if a := agent.answer(); a["error"] != nil {
		t.Fatalf("agent got %s", a)
	}
	err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: fc.ID, Paths: []string{filepath.Join(project, "a.txt")}})
	if !errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("person's answer: %v", err)
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: "f999", Cancel: true}); err == nil || errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("unknown id: %v", err)
	}
}

// Security: the person's sign-in answer reaches Chromium; the
// password never reaches a log, even when Chromium refuses it; a second
// answer gets "already answered", and so does the agent.
func TestAuthAnswerPasswordNotLogged(t *testing.T) {
	b, f, h, _, sid, logs := promptBrowser(t)
	f.setAnswer(func(c command) (any, bool) {
		if c.Method == "Fetch.continueWithAuth" {
			f.emit(map[string]any{"id": c.ID, "error": map[string]any{"code": -32000,
				"message": "Invalid state " + string(c.Params)}})
			return nil, false
		}
		return nil, false
	})
	f.event("Fetch.authRequired", map[string]any{"requestId": "interception-job-1.0",
		"authChallenge": map[string]any{"source": "Server", "origin": "https://intranet.example.com:8443",
			"scheme": "Basic", "realm": "Staff\x07"}}, sid)
	a := h.next("browserAuth").(proto.BrowserAuth)
	if a.Host != "intranet.example.com" || a.Scheme != "basic" || a.Realm != "Staff" || a.Target != "P1" {
		t.Fatalf("auth %+v", a)
	}
	const password = "pW-9fake.Secret"
	if err := b.answerAuth(proto.BrowserAuthAnswer{ID: a.ID, User: "raven-user", Password: password}); err != nil {
		t.Fatal(err)
	}
	c := f.waitMethod("Fetch.continueWithAuth")
	if c.SessionID != sid || !contains(c.Params, "ProvideCredentials") || !contains(c.Params, password) {
		t.Fatalf("continue %+v", c)
	}
	b.sync(t)
	if err := b.answerAuth(proto.BrowserAuthAnswer{ID: a.ID, Cancel: true}); !errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("second answer: %v", err)
	}
	agent, asid := agentOn(t, b)
	agent.send(map[string]any{"id": 2, "method": "Fetch.continueWithAuth", "sessionId": asid,
		"params": map[string]any{"requestId": "interception-job-1.0",
			"authChallengeResponse": map[string]any{"response": "CancelAuth"}}})
	if r := agent.answer(); !contains(r["error"], "already answered") {
		t.Fatalf("agent got %s", r)
	}
	if out := logs.all(); strings.Contains(out, password) || strings.Contains(out, "raven-user") {
		t.Fatalf("the log holds the credentials: %s", out)
	}
}

// The agent answers a sign-in request that waits in the proxy's session
// first; only its response fields reach Chromium; the person then gets
// "already answered". A proxy's challenge is Chromium's own.
func TestAuthAgentFirstAndProxy(t *testing.T) {
	b, f, h, _, sid, _ := promptBrowser(t)
	f.event("Fetch.authRequired", map[string]any{"requestId": "job-2",
		"authChallenge": map[string]any{"source": "Proxy", "origin": "http://gw:3128", "scheme": "basic"}}, sid)
	d := f.waitMethod("Fetch.continueWithAuth")
	if !contains(d.Params, `"Default"`) {
		t.Fatalf("proxy challenge %+v", d)
	}
	f.event("Fetch.authRequired", map[string]any{"requestId": "job-3",
		"authChallenge": map[string]any{"source": "Server", "origin": "https://b.example", "scheme": "digest"}}, sid)
	a := h.next("browserAuth").(proto.BrowserAuth)
	agent, asid := agentOn(t, b)
	agent.send(map[string]any{"id": 2, "method": "Fetch.continueWithAuth", "sessionId": asid,
		"params": map[string]any{"requestId": "job-3",
			"authChallengeResponse": map[string]any{"response": "ProvideCredentials", "username": "u", "password": "p", "extra": 1}}})
	if r := agent.answer(); r["error"] != nil {
		t.Fatalf("agent got %s", r)
	}
	c := f.waitFor(func(c command) bool { return c.Method == "Fetch.continueWithAuth" && contains(c.Params, "job-3") })
	if c.SessionID != sid || contains(c.Params, "extra") {
		t.Fatalf("continue %+v", c)
	}
	if err := b.answerAuth(proto.BrowserAuthAnswer{ID: a.ID, Cancel: true}); !errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("person's answer: %v", err)
	}
}

// Security: a selection over the cap is cut on a character
// boundary; the read runs in an isolated world with no user gesture.
func TestCopySelectionCut(t *testing.T) {
	_, f, h, _, sid, _ := promptBrowser(t)
	long := strings.Repeat("\u00e9", proto.BrowserSelectionBytes) + "\x07"
	f.setAnswer(func(c command) (any, bool) {
		if c.Method == "Page.createIsolatedWorld" {
			return map[string]any{"executionContextId": 5}, true
		}
		if c.Method == "Runtime.evaluate" {
			return map[string]any{"result": map[string]any{"type": "string", "value": long}}, true
		}
		return nil, false
	})
	h.send(proto.BrowserAction{Kind: "copySelection", Target: "P1"})
	s := h.next("browserSelection").(proto.BrowserSelection)
	if s.Target != "P1" || len(s.Text) != proto.BrowserSelectionBytes || strings.Contains(s.Text, "\x07") {
		t.Fatalf("selection of %d bytes", len(s.Text))
	}
	c := f.waitMethod("Runtime.evaluate")
	w := f.waitMethod("Page.createIsolatedWorld")
	if w.SessionID != sid || !contains(w.Params, `"frameId":"P1"`) {
		t.Fatalf("world %+v", w)
	}
	if c.SessionID != sid || !contains(c.Params, `"contextId":`) || !contains(c.Params, `"userGesture":false`) {
		t.Fatalf("evaluate %+v", c)
	}
}

// A dialog the person answered gets "already answered" for the agent; one
// the agent closed gets it for the person.
func TestDialogFirstAnswerWins(t *testing.T) {
	b, f, h, _, sid, _ := promptBrowser(t)
	f.event("Page.javascriptDialogOpening", map[string]any{"message": "Sure?", "type": "confirm"}, sid)
	d := h.next("browserDialog").(proto.BrowserDialog)
	if err := b.answerDialog(proto.BrowserDialogAnswer{ID: d.ID, Accept: true}); err != nil {
		t.Fatal(err)
	}
	if err := b.answerDialog(proto.BrowserDialogAnswer{ID: d.ID}); !errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("second answer: %v", err)
	}
	agent, asid := agentOn(t, b)
	agent.send(map[string]any{"id": 2, "method": "Page.handleJavaScriptDialog", "sessionId": asid,
		"params": map[string]any{"accept": false}})
	if r := agent.answer(); !contains(r["error"], "already answered") {
		t.Fatalf("agent got %s", r)
	}
	f.event("Page.javascriptDialogOpening", map[string]any{"message": "Again?", "type": "alert"}, sid)
	d2 := h.next("browserDialog").(proto.BrowserDialog)
	f.event("Page.javascriptDialogClosed", map[string]any{"result": true}, sid)
	b.sync(t)
	if err := b.answerDialog(proto.BrowserDialogAnswer{ID: d2.ID}); !errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("after the agent: %v", err)
	}
}
