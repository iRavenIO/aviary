package browser

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// openChooser opens a file chooser on P1's input node and returns its id.
func openChooser(t *testing.T, f *fakeChrome, h *hostSide, sid string, node int) string {
	t.Helper()
	f.event("Page.fileChooserOpened", map[string]any{"frameId": "P1", "mode": "selectSingle", "backendNodeId": node}, sid)
	return h.next("browserFileChooser").(proto.BrowserFileChooser).ID
}

// stagedFiles reads the files of a setFileInputFiles command.
func stagedFiles(t *testing.T, c command) []string {
	t.Helper()
	var p struct {
		Files []string `json:"files"`
	}
	if err := json.Unmarshal(c.Params, &p); err != nil {
		t.Fatal(err)
	}
	return p.Files
}

// Security: Chromium gets a staged copy of what was checked. The
// agent swaps the chosen file for a link after the answer: the copy still
// holds the checked bytes; the folder is 0750 and the file 0640; the copy
// goes when the page closes.
func TestChooserStagedCopy(t *testing.T) {
	b, f, h, project, sid, _ := promptBrowser(t)
	id := openChooser(t, f, h, sid, 7)
	chosen := filepath.Join(project, "a.txt")
	if err := os.WriteFile(chosen, []byte("checked"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: id, Paths: []string{chosen}}); err != nil {
		t.Fatal(err)
	}
	files := stagedFiles(t, f.waitMethod("DOM.setFileInputFiles"))
	if len(files) != 1 || !strings.HasPrefix(files[0], b.cfg.UploadDir+"/") || filepath.Base(files[0]) != "a.txt" {
		t.Fatalf("files %v", files)
	}
	secret := filepath.Join(realTemp(t), "Cookies")
	if err := os.WriteFile(secret, []byte("session"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(chosen); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secret, chosen); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(files[0])
	if err != nil || string(got) != "checked" {
		t.Fatalf("staged copy %q %v", got, err)
	}
	for path, mode := range map[string]os.FileMode{files[0]: 0o640, filepath.Dir(files[0]): 0o750, b.cfg.UploadDir: 0o750} {
		st, err := os.Lstat(path)
		if err != nil || st.Mode().Perm() != mode || st.Mode()&os.ModeSymlink != 0 {
			t.Fatalf("%s: %v %v", path, st.Mode(), err)
		}
	}
	f.event("Target.targetDestroyed", map[string]any{"targetId": "P1"}, "")
	b.sync(t)
	if _, err := os.Stat(files[0]); !os.IsNotExist(err) {
		t.Fatalf("copy kept after the page closed: %v", err)
	}
}

// Security: the agent's DOM.setFileInputFiles takes the same
// checks and gets copies; a path outside the folders is refused.
func TestAgentFilesCheckedAndStaged(t *testing.T) {
	b, f, _, project, _, _ := promptBrowser(t)
	agent, asid := agentOn(t, b)
	agent.send(map[string]any{"id": 2, "method": "DOM.setFileInputFiles", "sessionId": asid,
		"params": map[string]any{"files": []string{"/etc/passwd"}, "objectId": "o1"}})
	if a := agent.answer(); !contains(a["error"], "project folder") {
		t.Fatalf("agent got %s", a)
	}
	if f.has("DOM.setFileInputFiles") {
		t.Fatal("a refused path reached Chromium")
	}
	agent.send(map[string]any{"id": 3, "method": "DOM.setFileInputFiles", "sessionId": asid,
		"params": map[string]any{"files": []string{filepath.Join(project, "a.txt")}, "nodeId": 4}})
	files := stagedFiles(t, f.waitMethod("DOM.setFileInputFiles"))
	if len(files) != 1 || !strings.HasPrefix(files[0], b.cfg.UploadDir+"/") {
		t.Fatalf("files %v", files)
	}
}

// Security: after the person answers, the agent cannot replace
// the files by nodeId or objectId; nor while a chooser is open.
func TestAgentNodeIDRefusedOnPersonsInput(t *testing.T) {
	b, f, h, project, sid, _ := promptBrowser(t)
	agent, asid := agentOn(t, b)
	id := openChooser(t, f, h, sid, 7)
	agent.send(map[string]any{"id": 2, "method": "DOM.setFileInputFiles", "sessionId": asid,
		"params": map[string]any{"files": []string{filepath.Join(project, "a.txt")}, "nodeId": 3}})
	if a := agent.answer(); !contains(a["error"], "backendNodeId") {
		t.Fatalf("open chooser: agent got %s", a)
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: id, Paths: []string{filepath.Join(project, "a.txt")}}); err != nil {
		t.Fatal(err)
	}
	f.waitMethod("DOM.setFileInputFiles")
	for i, key := range []string{"objectId", "nodeId"} {
		agent.send(map[string]any{"id": 3 + i, "method": "DOM.setFileInputFiles", "sessionId": asid,
			"params": map[string]any{"files": []string{filepath.Join(project, "sub", "c.txt")}, key: 3}})
		if a := agent.answer(); a["error"] == nil {
			t.Fatalf("%s after the person: agent got %s", key, a)
		}
	}
	n := 0
	for _, c := range f.commands() {
		if c.Method == "DOM.setFileInputFiles" {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("%d setFileInputFiles reached Chromium", n)
	}
}

// Security: while the person holds the lock the agent's answer
// is held and wins nothing; the person answers, and on release the agent
// gets "already answered". The same for a sign-in request.
func TestLockedAgentAnswerDoesNotWin(t *testing.T) {
	b, f, h, project, sid, _ := promptBrowser(t)
	agent, asid := agentOn(t, b)
	id := openChooser(t, f, h, sid, 7)
	f.event("Fetch.authRequired", map[string]any{"requestId": "job-9",
		"authChallenge": map[string]any{"source": "Server", "origin": "https://b.example", "scheme": "basic"}}, sid)
	auth := h.next("browserAuth").(proto.BrowserAuth)
	b.setLock(true)
	agent.send(map[string]any{"id": 2, "method": "DOM.setFileInputFiles", "sessionId": asid,
		"params": map[string]any{"files": []string{filepath.Join(project, "sub", "c.txt")}, "backendNodeId": 7}})
	agent.send(map[string]any{"id": 3, "method": "Fetch.continueWithAuth", "sessionId": asid,
		"params": map[string]any{"requestId": "job-9", "authChallengeResponse": map[string]any{"response": "CancelAuth"}}})
	b.sync(t)
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: id, Paths: []string{filepath.Join(project, "a.txt")}}); err != nil {
		t.Fatalf("person's chooser answer under the lock: %v", err)
	}
	if err := b.answerAuth(proto.BrowserAuthAnswer{ID: auth.ID, Cancel: true}); err != nil {
		t.Fatalf("person's sign-in answer under the lock: %v", err)
	}
	b.setLock(false)
	for range 2 {
		if a := agent.answer(); !contains(a["error"], "already answered") {
			t.Fatalf("agent got %s", a)
		}
	}
	files := stagedFiles(t, f.waitMethod("DOM.setFileInputFiles"))
	if len(files) != 1 || filepath.Base(files[0]) != "a.txt" {
		t.Fatalf("files %v", files)
	}
}

// Security: a chooser ends with its page, and past the cap the
// oldest goes, so the cap never fills for good.
func TestPromptsExpire(t *testing.T) {
	b, f, h, project, sid, _ := promptBrowser(t)
	first := openChooser(t, f, h, sid, 1)
	ids := []string{first}
	for i := 2; i <= PromptsPerTarget+1; i++ {
		ids = append(ids, openChooser(t, f, h, sid, i))
	}
	b.mu.Lock()
	n := b.prompts.open()
	b.mu.Unlock()
	if n != PromptsPerTarget {
		t.Fatalf("%d open", n)
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: first, Cancel: true}); err == nil {
		t.Fatal("the oldest chooser stayed open past the cap")
	}
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: ids[1], Cancel: true}); err != nil {
		t.Fatal(err)
	}
	f.event("Page.frameNavigated", map[string]any{"frame": map[string]any{"id": "P1", "url": "https://b.example/"}}, sid)
	b.sync(t)
	err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: ids[2], Paths: []string{filepath.Join(project, "a.txt")}})
	if err == nil || errors.Is(err, errAlreadyAnswered) {
		t.Fatalf("chooser after navigation: %v", err)
	}
	last := openChooser(t, f, h, sid, 20)
	f.event("Target.targetDestroyed", map[string]any{"targetId": "P1"}, "")
	b.sync(t)
	if err := b.answerChooser(proto.BrowserFileChooserAnswer{ID: last, Cancel: true}); err == nil {
		t.Fatal("chooser open after its page closed")
	}
}

// Security: a file with a second hard link, a file of another
// owner and a file over the cap are refused.
func TestChosenFileLinksAndOwner(t *testing.T) {
	project, _, _ := promptRoots(t)
	a := filepath.Join(project, "a.txt")
	if err := os.Link(a, filepath.Join(project, "hard")); err != nil {
		t.Fatal(err)
	}
	c := chosenFile{roots: []string{project}}
	if _, err := openChosen(a, c); err == nil {
		t.Fatal("a file with two links was taken")
	}
	c.owners = []int{os.Getuid() + 1}
	if _, err := openChosen(filepath.Join(project, "sub", "c.txt"), c); err == nil {
		t.Fatal("a file of another owner was taken")
	}
	c.owners = []int{os.Getuid()}
	f, err := openChosen(filepath.Join(project, "sub", "c.txt"), c)
	if err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
	big := filepath.Join(project, "big")
	if err := os.WriteFile(big, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(big, UploadBytesMax+1); err != nil {
		t.Fatal(err)
	}
	u := newUploads(filepath.Join(realTemp(t), "uploads"), func() (int, int, error) { return -1, -1, nil })
	if _, _, err := u.stage([]string{big}, c); err == nil {
		t.Fatal("a file over the cap was staged")
	}
	if u.totals != [2]int64{} || len(u.size) != 0 {
		t.Fatalf("refused stage kept %v bytes", u.totals)
	}
}

// Security: the agent's drag with files or a file URL is refused;
// a drag of text passes.
func TestAgentDragWithFilesRefused(t *testing.T) {
	b, f, _, _, _, _ := promptBrowser(t)
	agent, asid := agentOn(t, b)
	for i, data := range []map[string]any{
		{"items": []any{}, "files": []string{"/var/lib/aviary-browser/profile/Default/Cookies"}, "dragOperationsMask": 1},
		{"items": []any{map[string]any{"mimeType": "text/uri-list", "data": "FILE:///etc/passwd"}}, "dragOperationsMask": 1},
	} {
		agent.send(map[string]any{"id": 2 + i, "method": "Input.dispatchDragEvent", "sessionId": asid,
			"params": map[string]any{"type": "drop", "x": 1, "y": 1, "data": data}})
		if a := agent.answer(); !contains(a["error"], "dragging files") {
			t.Fatalf("drag %d: agent got %s", i, a)
		}
	}
	if f.has("Input.dispatchDragEvent") {
		t.Fatal("a drag with files reached Chromium")
	}
	agent.send(map[string]any{"id": 9, "method": "Input.dispatchDragEvent", "sessionId": asid,
		"params": map[string]any{"type": "drop", "x": 1, "y": 1,
			"data": map[string]any{"items": []any{map[string]any{"mimeType": "text/plain", "data": "hi"}}, "dragOperationsMask": 1}}})
	f.waitMethod("Input.dispatchDragEvent")
}
