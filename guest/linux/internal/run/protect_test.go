package run

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"slices"
	"strings"
	"sync"
	"testing"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// fakeNode is one object of the fake file system of protectHost.
type fakeNode struct {
	kind pathKind
	link string
}

// protectHost is a Host and a Protector over an in-memory tree. Every mount
// call is recorded in order; the tree is never changed.
type protectHost struct {
	mu      sync.Mutex
	tree    map[string]fakeNode
	calls   []string
	roErr   error
	readDir int
}

func newProtectHost(nodes map[string]fakeNode) *protectHost {
	return &protectHost{tree: nodes}
}

func (h *protectHost) record(format string, args ...any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.calls = append(h.calls, fmt.Sprintf(format, args...))
}

func (h *protectHost) log() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return slices.Clone(h.calls)
}

func (h *protectHost) Mount(source, target, fstype string, flags MountFlags) error {
	h.record("mount %s %s %s %s", source, target, fstype, flags)
	return nil
}
func (h *protectHost) Bind(source, target string) error {
	h.record("bind %s %s", source, target)
	return nil
}
func (h *protectHost) MkdirAll(p string, _ fs.FileMode) error {
	h.record("mkdirall %s", p)
	return nil
}
func (h *protectHost) MkdirOwned(string, fs.FileMode, int, int) error { return nil }
func (h *protectHost) ReadDir(string) ([]fs.DirEntry, error) {
	h.mu.Lock()
	h.readDir++
	h.mu.Unlock()
	return nil, nil
}
func (h *protectHost) IsDir(p string) (bool, error) { return h.tree[p].kind == pathFolder, nil }

func (h *protectHost) Lookup(p string) (pathKind, error) {
	n, ok := h.tree[p]
	if !ok {
		return pathMissing, nil
	}
	return n.kind, nil
}
func (h *protectHost) LinkNames(p string) ([]string, error) {
	var out []string
	for k, n := range h.tree {
		if n.kind == pathLink && strings.HasPrefix(k, p+"/") && !strings.Contains(k[len(p)+1:], "/") {
			out = append(out, k[len(p)+1:])
		}
	}
	slices.Sort(out)
	return out, nil
}
func (h *protectHost) Readlink(p string) (string, error) {
	n := h.tree[p]
	if n.kind != pathLink {
		return "", errors.New("not a link")
	}
	return n.link, nil
}
func (h *protectHost) MakePrivate(p string) error {
	h.record("private %s", p)
	return nil
}
func (h *protectHost) BindReadOnly(source, target string) error {
	h.record("ro %s %s", source, target)
	return h.roErr
}
func (h *protectHost) Unmount(target string) error {
	h.record("unmount %s", target)
	return nil
}

const (
	testRoot = "/Users/dev/proj"
	testWS   = ShareMount + "/workspace"
)

func folderNode() fakeNode           { return fakeNode{kind: pathFolder} }
func fileNode() fakeNode             { return fakeNode{kind: pathOther} }
func symlinkNode(to string) fakeNode { return fakeNode{kind: pathLink, link: to} }
func inProj(rel string) string       { return testRoot + "/" + rel }
func testViews() []string            { return []string{testRoot, testWS} }
func bindSelf(p string) string       { return "bind " + p + " " + p }
func readOnly(p string) string       { return "ro " + p + " " + p }
func bothViews(rel string) [2]string { return [2]string{testRoot + "/" + rel, testWS + "/" + rel} }
func unmountOf(p string) string      { return "unmount " + p }
func privateOf(p string) string      { return "private " + p }

func gitTree() map[string]fakeNode {
	return map[string]fakeNode{
		testRoot:              folderNode(),
		inProj(".git"):        folderNode(),
		inProj(".git/hooks"):  folderNode(),
		inProj(".git/config"): fileNode(),
		inProj(".claude"):     folderNode(),
		inProj("src"):         folderNode(),
		inProj("src/main.go"): fileNode(),
	}
}

func TestProtectBindsAncestorsThenObjectsReadOnlyInBothViews(t *testing.T) {
	h := newProtectHost(gitTree())
	pr, err := protectPaths(h, h, testViews(), []string{".git/hooks", ".git/config", ".claude", ".vscode"})
	if err != nil {
		t.Fatal(err)
	}
	var want []string
	for i, v := range testViews() {
		// The share's workspace folder is bound onto itself before it is
		// made private: MS_PRIVATE on a folder that is not a mount point
		// fails with EINVAL.
		if i > 0 {
			want = append(want, bindSelf(v))
		}
		want = append(want, privateOf(v))
		want = append(want,
			bindSelf(v+"/.git"),
			readOnly(v+"/.claude"),
			readOnly(v+"/.git/config"),
			readOnly(v+"/.git/hooks"),
		)
	}
	if got := h.log(); !slices.Equal(got, want) {
		t.Fatalf("calls\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if got := pr.notProtectedLines(); !slices.Equal(got, []string{"not protected: .vscode (it does not exist)"}) {
		t.Fatalf("not protected %q", got)
	}
}

// Negative: the folder between the project root and a protected object must
// be a mount point, or the agent renames `.git` and makes a new
// `.git/hooks`. A deep entry needs every folder on the way.
func TestProtectBindsEveryAncestorBeforeTheObject(t *testing.T) {
	tree := gitTree()
	tree[inProj(".git/hooks/sub")] = folderNode()
	tree[inProj(".git/hooks/sub/x")] = fileNode()
	h := newProtectHost(tree)
	if _, err := protectPaths(h, h, testViews(), []string{".git/hooks/sub/x"}); err != nil {
		t.Fatal(err)
	}
	calls := h.log()
	for _, v := range testViews() {
		ro := slices.Index(calls, readOnly(v+"/.git/hooks/sub/x"))
		if ro < 0 {
			t.Fatalf("no read-only bind in %s: %q", v, calls)
		}
		for _, a := range []string{".git", ".git/hooks", ".git/hooks/sub"} {
			i := slices.Index(calls, bindSelf(v+"/"+a))
			if i < 0 || i > ro {
				t.Fatalf("%s/%s is not bound onto itself before the object: %q", v, a, calls)
			}
		}
	}
	// The share's workspace is bound onto itself; the project path is a
	// mount point already (the workspace bind).
	if !slices.Contains(calls, bindSelf(testWS)) || slices.Contains(calls, bindSelf(testRoot)) {
		t.Fatalf("view roots: %q", calls)
	}
}

// S1: a link at or above an entry cannot be pinned, so the entry is reported
// and nothing is mounted for it.
func TestProtectReportsALinkOnTheEntryPath(t *testing.T) {
	tree := gitTree()
	tree[inProj("conf")] = folderNode()
	tree[inProj("conf/claude")] = folderNode()
	tree[inProj(".vscode")] = symlinkNode("conf/claude")
	tree[inProj(".cursor")] = symlinkNode(testRoot + "/conf/claude")
	tree[inProj("lnk")] = symlinkNode("conf")
	h := newProtectHost(tree)
	pr, err := protectPaths(h, h, testViews(), []string{".vscode", ".cursor", "lnk/claude"})
	if err != nil {
		t.Fatal(err)
	}
	if calls := h.log(); len(calls) != 0 {
		t.Fatalf("mounts made for a link: %q", calls)
	}
	if len(pr.notProtectedLines()) != 3 {
		t.Fatalf("not protected %q", pr.notProtectedLines())
	}
	for _, e := range []string{".vscode", ".cursor", "lnk/claude"} {
		if pr.entryFor(e) != "" {
			t.Fatalf("%s counts as protected", e)
		}
	}
}

// S1: a link inside a protected folder that reaches a file of the project
// gets its target protected too; one that leaves the project is reported.
func TestProtectProtectsTheTargetOfALinkInsideAProtectedFolder(t *testing.T) {
	tree := gitTree()
	tree[inProj("scripts")] = folderNode()
	tree[inProj("scripts/hook.sh")] = fileNode()
	tree[inProj(".git/hooks/pre-commit")] = symlinkNode("../../scripts/hook.sh")
	tree[inProj(".git/hooks/post-commit")] = symlinkNode("/etc/passwd")
	tree["/etc/passwd"] = fileNode()
	h := newProtectHost(tree)
	pr, err := protectPaths(h, h, testViews(), []string{".git/hooks"})
	if err != nil {
		t.Fatal(err)
	}
	calls := h.log()
	for _, v := range testViews() {
		for _, want := range []string{bindSelf(v + "/scripts"), readOnly(v + "/scripts/hook.sh"), readOnly(v + "/.git/hooks")} {
			if !slices.Contains(calls, want) {
				t.Fatalf("missing %q in %q", want, calls)
			}
		}
		if slices.Contains(calls, readOnly(v+"/etc/passwd")) || slices.Contains(calls, readOnly(v+"/.git/hooks/pre-commit")) {
			t.Fatalf("wrong mount in %q", calls)
		}
	}
	lines := pr.notProtectedLines()
	if len(lines) != 1 || !strings.HasPrefix(lines[0], "not protected: .git/hooks/post-commit (") {
		t.Fatalf("not protected %q", lines)
	}
}

// Negative: a link that leaves the project is not followed, so nothing
// outside the project is made read-only or bound, and it is reported.
const linkReason = "a link is on its path and a link cannot be pinned"

func TestProtectSkipsALinkThatLeavesTheProject(t *testing.T) {
	tree := gitTree()
	tree[inProj(".claude")] = symlinkNode("../other/claude")
	tree[inProj(".vscode")] = symlinkNode("/etc")
	tree[inProj(".idea")] = symlinkNode(testRoot + "2/idea") // a sibling with the same prefix
	tree[inProj(".zed")] = symlinkNode("src/../../x")
	tree["/etc"] = folderNode()
	tree["/Users/dev/other/claude"] = folderNode()
	tree[testRoot+"2/idea"] = folderNode()
	h := newProtectHost(tree)
	pr, err := protectPaths(h, h, testViews(), []string{".claude", ".vscode", ".idea", ".zed"})
	if err != nil {
		t.Fatal(err)
	}
	if calls := h.log(); len(calls) != 0 {
		t.Fatalf("mounts made for links outside the project: %q", calls)
	}
	want := []string{
		"not protected: .claude (" + linkReason + ")",
		"not protected: .vscode (" + linkReason + ")",
		"not protected: .idea (" + linkReason + ")",
		"not protected: .zed (" + linkReason + ")",
	}
	if got := pr.notProtectedLines(); !slices.Equal(got, want) {
		t.Fatalf("got %q", got)
	}
}

// Negative: an entry with "..", an absolute one, or one that is not clean
// is refused before any lookup; one that is the project folder, a loop, or a
// file used as a folder is not protected either.
func TestProtectRefusesBadEntries(t *testing.T) {
	tree := gitTree()
	tree[inProj("loop")] = symlinkNode("loop")
	tree[inProj("self")] = symlinkNode(".")
	tree[inProj("abs-self")] = symlinkNode(testRoot)
	h := newProtectHost(tree)
	entries := []string{"../x", "/etc/passwd", "a/../b", ".", "", "a//b", "a/", "loop", "self", "abs-self", "src/main.go/x"}
	pr, err := protectPaths(h, h, testViews(), entries)
	if err != nil {
		t.Fatal(err)
	}
	if calls := h.log(); len(calls) != 0 {
		t.Fatalf("mounts made: %q", calls)
	}
	want := []string{
		"not protected: ../x (not a clean relative path)",
		"not protected: /etc/passwd (not a clean relative path)",
		"not protected: a/../b (not a clean relative path)",
		"not protected: . (not a clean relative path)",
		"not protected:  (not a clean relative path)",
		"not protected: a//b (not a clean relative path)",
		"not protected: a/ (not a clean relative path)",
		"not protected: loop (" + linkReason + ")",
		"not protected: self (" + linkReason + ")",
		"not protected: abs-self (" + linkReason + ")",
		"not protected: src/main.go/x (it does not exist)",
	}
	if got := pr.notProtectedLines(); !slices.Equal(got, want) {
		t.Fatalf("got\n%s", strings.Join(got, "\n"))
	}
}

// The resolver itself, as used for the links inside a protected folder.
func TestResolveFollowingLinksStopsOnLoopsAndTheProjectFolder(t *testing.T) {
	tree := gitTree()
	tree[inProj("loop")] = symlinkNode("loop")
	tree[inProj("self")] = symlinkNode(".")
	tree[inProj("abs-self")] = symlinkNode(testRoot)
	h := newProtectHost(tree)
	for rel, want := range map[string]string{"loop": "too many links", "self": "it is the project folder", "abs-self": "it is the project folder"} {
		if obj, reason, err := resolveProtected(h, testRoot, rel, true); err != nil || obj != "" || reason != want {
			t.Fatalf("%s: %q %q %v", rel, obj, reason, err)
		}
	}
}

func TestProtectFailedReadOnlyBindIsAnError(t *testing.T) {
	h := newProtectHost(gitTree())
	h.roErr = errors.New("EPERM")
	if _, err := protectPaths(h, h, testViews(), []string{".claude"}); err == nil {
		t.Fatal("a failed read-only bind was not an error")
	}
}

func TestLiftRemovesOnlyThatMountInBothViews(t *testing.T) {
	h := newProtectHost(gitTree())
	pr, err := protectPaths(h, h, testViews(), []string{"src", ".git/config"})
	if err != nil {
		t.Fatal(err)
	}
	before := len(h.log())
	ok, err := pr.lift("src")
	if err != nil || !ok {
		t.Fatalf("lift: %v %v", ok, err)
	}
	want := []string{unmountOf(bothViews("src")[0]), unmountOf(bothViews("src")[1])}
	if got := h.log()[before:]; !slices.Equal(got, want) {
		t.Fatalf("lift calls %q, want %q", got, want)
	}
	if pr.object("src") != "" || pr.object(".git/config") != ".git/config" {
		t.Fatal("the wrong object was lifted")
	}
	// Lifted already, and an entry that is not protected: nothing.
	before = len(h.log())
	for _, target := range []string{"src", ".git", ".git/hooks", ".claude", "../x"} {
		if ok, err := pr.lift(target); ok || err != nil {
			t.Fatalf("lift %s: %v %v", target, ok, err)
		}
	}
	if got := h.log()[before:]; len(got) != 0 {
		t.Fatalf("calls for nothing protected: %q", got)
	}
}

func TestLiftByEntryOrObjectAndKeepsADeeperProtection(t *testing.T) {
	tree := gitTree()
	tree[inProj(".vscode")] = folderNode()
	tree[inProj(".vscode/deep")] = folderNode()
	h := newProtectHost(tree)
	pr, err := protectPaths(h, h, testViews(), []string{".vscode", ".vscode/deep"})
	if err != nil {
		t.Fatal(err)
	}
	before := len(h.log())
	if ok, err := pr.lift(".vscode"); !ok || err != nil {
		t.Fatalf("lift: %v %v", ok, err)
	}
	var want []string
	for _, v := range testViews() {
		want = append(want, unmountOf(v+"/.vscode/deep"), unmountOf(v+"/.vscode"), readOnly(v+"/.vscode/deep"))
	}
	if got := h.log()[before:]; !slices.Equal(got, want) {
		t.Fatalf("lift calls\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if pr.object(".vscode/deep") == "" {
		t.Fatal("the deeper protection was lifted")
	}
}

// S2: a fixed path is never lifted, whatever name or case it is reached by,
// and nothing is mounted or unmounted.
func TestLiftNeverLiftsAFixedPath(t *testing.T) {
	tree := gitTree()
	tree[inProj(".CLAUDE")] = folderNode() // another name for it on a case-blind volume
	tree[inProj(".Git")] = folderNode()
	tree[inProj(".Git/Hooks")] = folderNode()
	tree[inProj(".claude/sub")] = folderNode()
	h := newProtectHost(tree)
	entries := []string{".git/hooks", ".git/config", ".claude", ".CLAUDE", ".Git/Hooks", ".claude/sub"}
	pr, err := protectPaths(h, h, testViews(), entries)
	if err != nil {
		t.Fatal(err)
	}
	before := len(h.log())
	for _, e := range entries {
		if ok, err := pr.lift(e); ok || err == nil {
			t.Fatalf("lift %s: %v %v", e, ok, err)
		}
		if !pr.fixed(pr.object(e)) {
			t.Fatalf("%s is not fixed", e)
		}
	}
	if got := h.log()[before:]; len(got) != 0 {
		t.Fatalf("calls %q", got)
	}
	if pr.object(".git/hooks") == "" || pr.object(".claude") == "" {
		t.Fatal("a fixed path stopped being protected")
	}
}

// S2: lifting .git (a folder) is allowed and keeps the fixed paths below it.
func TestLiftOfAFolderAboveAFixedPathKeepsIt(t *testing.T) {
	h := newProtectHost(gitTree())
	pr, err := protectPaths(h, h, testViews(), []string{".git", ".git/hooks"})
	if err != nil {
		t.Fatal(err)
	}
	if ok, err := pr.lift(".git"); !ok || err != nil {
		t.Fatalf("lift: %v %v", ok, err)
	}
	if pr.object(".git/hooks") == "" {
		t.Fatal("the fixed path was lifted")
	}
}

// failingProtector wraps protectHost and fails the nth Unmount or read-only
// bind after arming.
type failingProtector struct {
	*protectHost
	failUnmount int // fail the Unmount with this number (1-based) after arming; 0 never
	failRO      int
	armed       bool
	nUnm, nRO   int
}

func (f *failingProtector) Unmount(p string) error {
	if f.armed {
		f.nUnm++
		if f.nUnm == f.failUnmount {
			f.record("unmount-failed %s", p)
			return errors.New("busy")
		}
	}
	return f.protectHost.Unmount(p)
}

func (f *failingProtector) BindReadOnly(s, p string) error {
	if f.armed {
		f.nRO++
		if f.nRO == f.failRO {
			f.record("ro-failed %s", p)
			return errors.New("denied")
		}
	}
	return f.protectHost.BindReadOnly(s, p)
}

// S7: a lift that fails in the second view puts the first view back, and the
// protection stays as it was.
func TestLiftFailureRestoresBothViews(t *testing.T) {
	for _, tc := range []struct {
		name       string
		unmountNth int
		roNth      int
	}{{"second view unmount", 2, 0}, {"first view unmount", 1, 0}} {
		t.Run(tc.name, func(t *testing.T) {
			ph := newProtectHost(gitTree())
			f := &failingProtector{protectHost: ph, failUnmount: tc.unmountNth, failRO: tc.roNth}
			pr, err := protectPaths(f, f, testViews(), []string{"src"})
			if err != nil {
				t.Fatal(err)
			}
			f.armed = true
			before := len(ph.log())
			if ok, err := pr.lift("src"); ok || err == nil {
				t.Fatalf("lift: %v %v", ok, err)
			}
			// Every view that was unmounted is bound read-only again.
			on := map[string]bool{testRoot + "/src": true, testWS + "/src": true}
			for _, c := range ph.log()[before:] {
				switch {
				case strings.HasPrefix(c, "unmount "):
					on[strings.TrimPrefix(c, "unmount ")] = false
				case strings.HasPrefix(c, "ro "):
					on[strings.Fields(c)[1]] = true
				}
			}
			for p, v := range on {
				if !v {
					t.Fatalf("%s stayed writable: %q", p, ph.log())
				}
			}
			if pr.object("src") != "src" {
				t.Fatal("the state says src is not protected")
			}
		})
	}
}

// S7: a failure when the deeper object is bound again puts the whole object back.
func TestLiftFailureWhileRebindingADeeperObjectRestoresIt(t *testing.T) {
	tree := gitTree()
	tree[inProj(".vscode")] = folderNode()
	tree[inProj(".vscode/deep")] = folderNode()
	ph := newProtectHost(tree)
	f := &failingProtector{protectHost: ph}
	pr, err := protectPaths(f, f, testViews(), []string{".vscode", ".vscode/deep"})
	if err != nil {
		t.Fatal(err)
	}
	f.armed, f.failRO = true, 1 // the first re-bind of deep
	if ok, err := pr.lift(".vscode"); ok || err == nil {
		t.Fatalf("lift: %v %v", ok, err)
	}
	if pr.object(".vscode") == "" || pr.object(".vscode/deep") == "" {
		t.Fatal("the state changed")
	}
	log := ph.log()
	last := log[len(log)-2:]
	if last[0] != readOnly(testRoot+"/.vscode") || last[1] != readOnly(testRoot+"/.vscode/deep") {
		t.Fatalf("restore calls %q", log)
	}
}

func directConfigure(t *testing.T) proto.ConfigureRun {
	m := testConfigure(t.TempDir())
	m.FilesystemMode = proto.FilesystemModeDirect
	m.MountPath = testRoot
	m.WorkingFolder = testRoot
	m.ProtectedPaths = []string{".git/hooks", ".claude"}
	if err := m.Validate(); err != nil {
		t.Fatal(err)
	}
	return m
}

func TestConfigureDirectMakesNoLocalFoldersAndProtectsAfterTheBind(t *testing.T) {
	h := newProtectHost(gitTree())
	var logged []string
	pr, err := setUpFiles(h, directConfigure(t), func(f string, a ...any) { logged = append(logged, fmt.Sprintf(f, a...)) })
	if err != nil {
		t.Fatal(err)
	}
	calls := h.log()
	head := []string{
		"mkdirall " + ShareMount,
		"mount " + proto.ShareTagValue + " " + ShareMount + " virtiofs nosuid,nodev",
		"mkdirall " + testRoot,
		"bind " + testWS + " " + testRoot,
		privateOf(testRoot),
	}
	if len(calls) < len(head) || !slices.Equal(calls[:len(head)], head) {
		t.Fatalf("calls %q", calls)
	}
	for _, c := range calls {
		if strings.Contains(c, LocalFolders) {
			t.Fatalf("a VM-local folder in a direct run: %q", c)
		}
	}
	if h.readDir != 0 {
		t.Fatal("a direct run looked for VM-local folders")
	}
	if pr.object(".git/hooks") != ".git/hooks" || pr.object(".claude") != ".claude" {
		t.Fatal("not protected")
	}
	if len(logged) != 0 {
		t.Fatalf("logged %q", logged)
	}
}

func TestConfigureDirectLogsWhatIsNotProtected(t *testing.T) {
	h := newProtectHost(gitTree())
	m := directConfigure(t)
	m.ProtectedPaths = []string{".husky"}
	var logged []string
	if _, err := setUpFiles(h, m, func(f string, a ...any) { logged = append(logged, fmt.Sprintf(f, a...)) }); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(logged, []string{"not protected: .husky (it does not exist)"}) {
		t.Fatalf("logged %q", logged)
	}
}

// Negative: an isolated run makes no protected mount, even with entries.
func TestConfigureIsolatedMakesNoProtectedMounts(t *testing.T) {
	h := newProtectHost(gitTree())
	m := testConfigure(t.TempDir())
	m.MountPath = testRoot
	m.ProtectedPaths = []string{".git/hooks"} // refused by Validate; checked here anyway
	pr, err := setUpFiles(h, m, nolog)
	if err != nil {
		t.Fatal(err)
	}
	if pr != nil {
		t.Fatal("an isolated run has protected paths")
	}
	for _, c := range h.log() {
		if strings.HasPrefix(c, "ro ") || strings.HasPrefix(c, "private ") {
			t.Fatalf("protected mount in an isolated run: %q", c)
		}
	}
}

func TestConfigureDirectWithoutAProtectorFails(t *testing.T) {
	h := &fakeHost{base: t.TempDir()}
	if _, err := setUpFiles(h, directConfigure(t), nolog); err == nil {
		t.Fatal("a host that cannot protect paths was accepted")
	}
}

// pathRunner is an access runner whose run protects .git/hooks.
func pathRunner(t *testing.T, answer bool) (*Runner, *protectHost, string, chan proto.AccessRequest) {
	t.Helper()
	seen := make(chan proto.AccessRequest, 4)
	r, sock := accessRunner(t, Config{}, func(_ context.Context, req proto.AccessRequest) bool {
		seen <- req
		return answer
	})
	h := newProtectHost(gitTree())
	pr, err := protectPaths(h, h, testViews(), []string{"src", ".git/hooks", ".git/config"})
	if err != nil {
		t.Fatal(err)
	}
	r.mu.Lock()
	r.protect = pr
	r.mu.Unlock()
	return r, h, sock, seen
}

func TestPathGrantLiftsTheProtection(t *testing.T) {
	_, h, sock, seen := pathRunner(t, true)
	before := len(h.log())
	if got := askAccess(t, sock, []byte(`{"kind":"path","target":"src","reason":"edit it"}`+"\n")); got != "allowed\n" {
		t.Fatalf("answer %q", got)
	}
	req := <-seen
	if req.Kind != proto.AccessKindPath || req.Target != "src" {
		t.Fatalf("forwarded %+v", req)
	}
	want := []string{unmountOf(bothViews("src")[0]), unmountOf(bothViews("src")[1])}
	if got := h.log()[before:]; !slices.Equal(got, want) {
		t.Fatalf("calls %q", got)
	}
}

// A target below a protected entry stands for the entry: the host is asked
// about the entry, and the grant lifts the entry's bind.
func TestPathRequestUnderAnEntryIsAskedAsTheEntry(t *testing.T) {
	_, h, sock, seen := pathRunner(t, true)
	before := len(h.log())
	if got := askAccess(t, sock, []byte(`{"kind":"path","target":"src/main.go"}`+"\n")); got != "allowed\n" {
		t.Fatalf("answer %q", got)
	}
	if req := <-seen; req.Target != "src" {
		t.Fatalf("forwarded %+v", req)
	}
	want := []string{unmountOf(bothViews("src")[0]), unmountOf(bothViews("src")[1])}
	if got := h.log()[before:]; !slices.Equal(got, want) {
		t.Fatalf("calls %q", got)
	}
}

// The w-direct case: a protected folder entry, a request for a file inside
// it with a reason; the host is asked about the entry.
func TestPathRequestForAFileInAProtectedFolderReachesTheHostAsTheEntry(t *testing.T) {
	seen := make(chan proto.AccessRequest, 1)
	r, sock := accessRunner(t, Config{}, func(_ context.Context, req proto.AccessRequest) bool {
		seen <- req
		return true
	})
	tree := gitTree()
	tree[inProj(".vscode")] = folderNode()
	tree[inProj(".vscode/tasks.json")] = fileNode()
	h := newProtectHost(tree)
	pr, err := protectPaths(h, h, testViews(), []string{".git/hooks", ".git/config", ".claude", ".vscode"})
	if err != nil {
		t.Fatal(err)
	}
	r.mu.Lock()
	r.protect = pr
	r.mu.Unlock()
	line := `{"kind":"path","target":".vscode/tasks.json","reason":"w-direct test"}` + "\n"
	if got := askAccess(t, sock, []byte(line)); got != "allowed\n" {
		t.Fatalf("answer %q", got)
	}
	if req := <-seen; req.Target != ".vscode" || req.Kind != proto.AccessKindPath {
		t.Fatalf("forwarded %+v", req)
	}
}

func TestPathDenyLiftsNothing(t *testing.T) {
	_, h, sock, _ := pathRunner(t, false)
	before := len(h.log())
	if got := askAccess(t, sock, []byte(`{"kind":"path","target":"src"}`+"\n")); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	if got := h.log()[before:]; len(got) != 0 {
		t.Fatalf("calls %q", got)
	}
}

// Negative: a path request for a path that is not under a protected entry
// (a string prefix is not enough), or with a bad target, never reaches the
// host and changes no mount.
func TestPathRequestForAnUnprotectedPathIsDeniedHere(t *testing.T) {
	_, h, sock, seen := pathRunner(t, true)
	before := len(h.log())
	for _, target := range []string{"srcx", "srcx/a", "sr", ".git", "../x", "src/../x", "/etc/passwd", ".claude", ".claude/settings.json"} {
		line := fmt.Sprintf(`{"kind":"path","target":%q}`+"\n", target)
		if got := askAccess(t, sock, []byte(line)); got != "denied\n" {
			t.Fatalf("%s: answer %q", target, got)
		}
	}
	select {
	case req := <-seen:
		t.Fatalf("forwarded %+v", req)
	default:
	}
	if got := h.log()[before:]; len(got) != 0 {
		t.Fatalf("calls %q", got)
	}
}

// Security negative (S2): a fixed path is denied in the guest, by its name or
// a path below it, and never reaches the host.
func TestPathRequestForAFixedPathIsDeniedHere(t *testing.T) {
	_, h, sock, seen := pathRunner(t, true)
	before := len(h.log())
	for _, target := range []string{".git/hooks", ".git/hooks/pre-commit", ".git/config"} {
		line := fmt.Sprintf(`{"kind":"path","target":%q}`+"\n", target)
		if got := askAccess(t, sock, []byte(line)); got != "denied\n" {
			t.Fatalf("%s: answer %q", target, got)
		}
	}
	select {
	case req := <-seen:
		t.Fatalf("forwarded %+v", req)
	default:
	}
	if got := h.log()[before:]; len(got) != 0 {
		t.Fatalf("calls %q", got)
	}
}

func TestPathRequestInAnIsolatedRunIsDenied(t *testing.T) {
	seen := make(chan proto.AccessRequest, 1)
	_, sock := accessRunner(t, Config{}, func(_ context.Context, req proto.AccessRequest) bool {
		seen <- req
		return true
	})
	if got := askAccess(t, sock, []byte(`{"kind":"path","target":".git/hooks"}`+"\n")); got != "denied\n" {
		t.Fatalf("answer %q", got)
	}
	if len(seen) != 0 {
		t.Fatal("forwarded")
	}
}
