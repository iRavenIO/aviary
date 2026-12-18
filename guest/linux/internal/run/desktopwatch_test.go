package run

import (
	"context"
	"fmt"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Desktop SSH plan 9.4: roots are read-only, a folder starts writable or
// becomes writable after the person allows it, and what is protected stays
// read-only inside it.

type fakeProc struct {
	procs map[int]fakeProcess
}

type fakeProcess struct {
	uid      int
	exe, cwd string
}

func (f fakeProc) PIDs() ([]int, error) {
	var out []int
	for pid := range f.procs {
		out = append(out, pid)
	}
	slices.Sort(out)
	return out, nil
}
func (f fakeProc) Owner(pid int) (int, error)  { return f.procs[pid].uid, nil }
func (f fakeProc) Exe(pid int) (string, error) { return f.procs[pid].exe, nil }
func (f fakeProc) Cwd(pid int) (string, error) { return f.procs[pid].cwd, nil }

// desktopFixture is a configured run of two roots with a repository in
// /Users/dev/a/proj, and a watcher over a fake /proc.
type desktopFixture struct {
	h     *scanHost
	m     proto.ConfigureRun
	d     *desktopWatch
	proc  fakeProc
	exe   string
	mu    sync.Mutex
	asked []proto.AccessRequest
	allow func(proto.AccessRequest) bool
}

func newDesktopFixture(t *testing.T, edit func(*proto.ConfigureRun)) *desktopFixture {
	t.Helper()
	h := newScanHost(t)
	h.mk(t, ShareMount+"/root0/proj/.git/hooks/", ShareMount+"/root0/proj/.git/config", ShareMount+"/root0/other/",
		ShareMount+"/root0/proj/sub/", ShareMount+"/root1/x/",
		"/Users/dev/a/proj/.git/hooks/", "/Users/dev/a/proj/.git/config", "/Users/dev/a/other/",
		"/Users/dev/a/proj/sub/", "/Users/dev/b/c/x/")
	m := rootsConfigure(t, scanRoot0, "/Users/dev/b/c")
	if edit != nil {
		edit(&m)
	}
	f := &desktopFixture{h: h, m: m, proc: fakeProc{procs: map[int]fakeProcess{}}, allow: func(proto.AccessRequest) bool { return true }}
	f.exe = m.GuestUser.Home + "/.claude/remote/ccd-cli/2.1/claude"
	_, log := collect()
	h.hide(m)
	pr, err := setUpFiles(h, m, log)
	if err != nil {
		t.Fatal(err)
	}
	r := &Runner{cfg: Config{Host: h, Log: log, Proc: f.proc}}
	r.onAccess = func(_ context.Context, req proto.AccessRequest) (bool, string) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.asked = append(f.asked, req)
		return f.allow(req), ""
	}
	f.d = newDesktopWatch(r, m, pr)
	return f
}

func (f *desktopFixture) setProcs(p map[int]fakeProcess) {
	f.proc.procs = p
	f.d.proc = f.proc
}

func (f *desktopFixture) uid() int { return int(f.m.GuestUser.UID) }

func (f *desktopFixture) look() { f.d.look(context.Background()) }

func (f *desktopFixture) count(prefix string) int {
	n := 0
	for _, c := range f.h.log() {
		if strings.HasPrefix(c, prefix) {
			n++
		}
	}
	return n
}

// binds returns the read-write binds of a share folder onto another path (not
// the folders bound onto themselves by the protection).
func (f *desktopFixture) binds() []string {
	var out []string
	for _, c := range f.h.log() {
		if fl := strings.Fields(c); len(fl) == 3 && fl[0] == "bind" && fl[1] != fl[2] {
			out = append(out, c)
		}
	}
	return out
}

func (f *desktopFixture) index(call string) int { return slices.Index(f.h.log(), call) }

func TestRootsAreReadOnlyByDefault(t *testing.T) {
	f := newDesktopFixture(t, nil)
	if b := f.binds(); len(b) != 0 {
		t.Fatalf("a read-write bind without a grant: %q", b)
	}
	if f.index("robind "+ShareMount+"/root0 "+scanRoot0) < 0 || f.index("robind "+ShareMount+"/root1 /Users/dev/b/c") < 0 {
		t.Fatalf("roots not bound read-only: %q", f.h.log())
	}
}

func TestWritableListAtStartKeepsProtectedPathsReadOnly(t *testing.T) {
	f := newDesktopFixture(t, func(m *proto.ConfigureRun) { m.DirectRoots[0].Writable = []string{"/Users/dev/a/proj"} })
	bind := f.index("bind " + ShareMount + "/root0/proj /Users/dev/a/proj")
	hooks := f.index("ro /Users/dev/a/proj/.git/hooks")
	if bind < 0 || hooks < 0 || hooks < bind {
		t.Fatalf("the folder is not bound before its protected paths (bind %d, hooks %d): %q", bind, hooks, f.h.log())
	}
	if f.index("bind "+ShareMount+"/root0/other /Users/dev/a/other") >= 0 {
		t.Fatal("a sibling was made writable")
	}
}

// Negative: a folder that is a link in the share is not bound, since its
// target would be read in the guest.
func TestWritableLinkInTheShareIsRefused(t *testing.T) {
	h := newScanHost(t)
	if err := os.Symlink("/etc", h.real(ShareMount+"/root0/evil")); err != nil {
		t.Fatal(err)
	}
	m := rootsConfigure(t, scanRoot0)
	m.ProtectedPaths = nil
	m.DirectRoots[0].Writable = []string{"/Users/dev/a/evil"}
	h.hide(m)
	_, log := collect()
	if _, err := setUpFiles(h, m, log); err == nil {
		t.Fatal("a link as a writable folder was accepted")
	}
	if slices.ContainsFunc(h.log(), func(c string) bool { return strings.HasPrefix(c, "bind ") }) {
		t.Fatalf("bound: %q", h.log())
	}
	// A writable folder outside its root is refused where it is bound too.
	m.DirectRoots[0].Writable = []string{"/Users/dev/ab"}
	if _, err := setUpDirectRoots(newScanHost(t), m, log); err == nil {
		t.Fatal("a writable folder outside the root was accepted")
	}
}

func TestWatcherAsksOncePerFolderAndIgnoresTheRest(t *testing.T) {
	f := newDesktopFixture(t, nil)
	f.allow = func(proto.AccessRequest) bool { return false }
	f.setProcs(map[int]fakeProcess{
		1: {f.uid(), f.exe, "/Users/dev/a/other"},
		2: {f.uid(), f.exe, "/Users/dev/a/other"},                                    // same folder: once
		3: {f.uid() + 1, f.exe, "/Users/dev/a/proj"},                                 // another user
		4: {f.uid(), "/usr/bin/vim", "/Users/dev/a/proj"},                            // another program
		5: {f.uid(), f.m.GuestUser.Home + "/.claude/remotex/c", "/Users/dev/a/proj"}, // a look-alike folder
		6: {f.uid(), f.exe, "/tmp"},                                                  // not in a root
		7: {f.uid(), f.exe, "/Users/dev/ab"},                                         // beside a root
	})
	f.look()
	f.look()
	if len(f.asked) != 1 {
		t.Fatalf("%d requests, want 1: %+v", len(f.asked), f.asked)
	}
	req := f.asked[0]
	if req.Kind != proto.AccessKindPath || req.Target != "/Users/dev/a/other" ||
		req.Reason != "Claude Desktop wants to change files in /Users/dev/a/other" || req.Validate() != nil {
		t.Fatalf("request: %+v (%v)", req, req.Validate())
	}
}

func TestDenyStaysReadOnlyAndIsNotAskedAgain(t *testing.T) {
	f := newDesktopFixture(t, nil)
	f.allow = func(proto.AccessRequest) bool { return false }
	f.setProcs(map[int]fakeProcess{1: {f.uid(), f.exe, "/Users/dev/a/other"}})
	f.look()
	f.look()
	if len(f.asked) != 1 || len(f.binds()) != 0 {
		t.Fatalf("asked %d, binds %q", len(f.asked), f.binds())
	}
}

func TestAllowMakesTheFolderWritableAndProtectsAgain(t *testing.T) {
	f := newDesktopFixture(t, nil)
	before := f.count("ro /Users/dev/a/proj/.git/hooks")
	if before != 1 {
		t.Fatalf("hooks protected %d times at start", before)
	}
	f.setProcs(map[int]fakeProcess{1: {f.uid(), f.exe, "/Users/dev/a/proj"}})
	f.look()
	bind := f.index("bind " + ShareMount + "/root0/proj /Users/dev/a/proj")
	if bind < 0 {
		t.Fatalf("not bound: %q", f.h.log())
	}
	if f.count("ro /Users/dev/a/proj/.git/hooks") != 2 || f.count("ro /Users/dev/a/proj/.git/config") != 2 {
		t.Fatalf("protected paths not applied again: %q", f.h.log())
	}
	log := f.h.log()
	last := -1
	for i, c := range log {
		if c == "ro /Users/dev/a/proj/.git/hooks" {
			last = i
		}
	}
	if last < bind {
		t.Fatal("the protected path was made read-only before the new bind, which hides it")
	}
	// A sibling is still read-only, and a second look asks no more.
	if f.index("bind "+ShareMount+"/root0/other /Users/dev/a/other") >= 0 {
		t.Fatal("a sibling was made writable")
	}
	f.look()
	if len(f.asked) != 1 {
		t.Fatalf("asked again: %d", len(f.asked))
	}
	// A process below the writable folder needs no request.
	f.setProcs(map[int]fakeProcess{2: {f.uid(), f.exe, "/Users/dev/a/proj/sub"}})
	f.look()
	if len(f.asked) != 1 {
		t.Fatalf("asked for a folder in a writable folder: %d", len(f.asked))
	}
}

// Negative: an allowed folder that lies inside a protected path is not bound
// read-write, whatever the answer: it would open a hole in the protection.
func TestAllowInsideAProtectedPathIsRefused(t *testing.T) {
	f := newDesktopFixture(t, nil)
	f.setProcs(map[int]fakeProcess{1: {f.uid(), f.exe, "/Users/dev/a/proj/.git/hooks"}})
	f.look()
	if len(f.asked) != 1 {
		t.Fatalf("asked %d", len(f.asked))
	}
	if len(f.binds()) != 0 {
		t.Fatalf("a protected folder was bound read-write: %q", f.binds())
	}
}

// Negative: a run cannot make the person answer without end.
func TestWatcherAsksAtMostMaxDesktopAsks(t *testing.T) {
	f := newDesktopFixture(t, nil)
	f.allow = func(proto.AccessRequest) bool { return false }
	procs := map[int]fakeProcess{}
	for i := range MaxDesktopAsks + 5 {
		procs[i+1] = fakeProcess{f.uid(), f.exe, fmt.Sprintf("/Users/dev/a/d%d", i)}
	}
	f.setProcs(procs)
	f.look()
	if len(f.asked) != MaxDesktopAsks {
		t.Fatalf("%d requests, want %d", len(f.asked), MaxDesktopAsks)
	}
}

func TestAllowOnARootBindsTheWholeRootAndKeepsWritableBelow(t *testing.T) {
	f := newDesktopFixture(t, func(m *proto.ConfigureRun) { m.DirectRoots[1].Writable = []string{"/Users/dev/b/c/x"} })
	f.setProcs(map[int]fakeProcess{1: {f.uid(), f.exe, "/Users/dev/b/c"}})
	f.look()
	first := f.index("bind " + ShareMount + "/root1 /Users/dev/b/c")
	if first < 0 {
		t.Fatalf("root not bound: %q", f.h.log())
	}
	if f.count("bind "+ShareMount+"/root1/x /Users/dev/b/c/x") != 2 {
		t.Fatalf("the writable folder below was not bound again: %q", f.h.log())
	}
}

// A grant for one root must not reach another root's mount. Binds of the one
// share are peers by default, so the share and every bind of it are private
// mounts, set before the next bind (seen in the VM: a grant in one root left
// another read-write).
func TestMountsArePrivateBeforeAnyGrant(t *testing.T) {
	f := newDesktopFixture(t, func(m *proto.ConfigureRun) { m.DirectRoots[0].Writable = []string{"/Users/dev/a/proj"} })
	f.setProcs(map[int]fakeProcess{1: {f.uid(), f.exe, "/Users/dev/a/other"}})
	f.look()
	share := f.index("private " + ShareMount)
	for _, c := range []string{"robind " + ShareMount + "/root0 " + scanRoot0, "robind " + ShareMount + "/root1 /Users/dev/b/c"} {
		if i := f.index(c); share < 0 || i < share {
			t.Fatalf("%s before the share is private (%d, %d)", c, i, share)
		}
	}
	for _, p := range []string{scanRoot0, "/Users/dev/b/c", "/Users/dev/a/proj", "/Users/dev/a/other"} {
		if f.index("private "+p) < 0 {
			t.Fatalf("%s is not a private mount: %q", p, f.h.log())
		}
	}
	// Every read-write bind of a share folder is followed by its private call.
	log := f.h.log()
	for i, c := range log {
		if fl := strings.Fields(c); len(fl) == 3 && fl[0] == "bind" && fl[1] != fl[2] && (i+1 >= len(log) || log[i+1] != "private "+fl[2]) {
			t.Fatalf("%s is not followed by private: %q", c, log)
		}
	}
}

// leakyHost reports the root rw until it is bound read-only again, as a mount
// that a grant left writable would be.
type leakyHost struct {
	*scanHost
	mu  sync.Mutex
	rw  map[string]bool
	bad string
}

func (h *leakyHost) MountOptions(p string) ([]string, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.rw[p] {
		return []string{"rw,relatime"}, nil
	}
	return []string{"rw,relatime", "ro,nosuid,nodev"}, nil
}

func (h *leakyHost) BindReadOnly(s, t string) error {
	h.mu.Lock()
	if s != t {
		delete(h.rw, t)
	}
	h.mu.Unlock()
	return h.scanHost.BindReadOnly(s, t)
}

func TestRootLeftReadWriteIsLoggedAndBoundReadOnlyAgain(t *testing.T) {
	f := newDesktopFixture(t, nil)
	leaky := &leakyHost{scanHost: f.h, rw: map[string]bool{}}
	f.d.h, f.d.p = leaky, leaky
	lines, log := collect()
	f.d.log = log
	// A grant in root A, after which root B is read-write.
	f.setProcs(map[int]fakeProcess{1: {f.uid(), f.exe, "/Users/dev/a/other"}})
	leaky.rw["/Users/dev/b/c"] = true
	f.look()
	text := strings.Join(*lines, "\n")
	if !strings.Contains(text, "root /Users/dev/b/c is not read-only") || !strings.Contains(text, "root /Users/dev/b/c is read-only again") {
		t.Fatalf("log:\n%s", text)
	}
	if !strings.Contains(text, "root /Users/dev/a mounts at its path: [rw,relatime | ro,nosuid,nodev]") {
		t.Fatalf("no line with the options of root A:\n%s", text)
	}
	if f.count("robind "+ShareMount+"/root1 /Users/dev/b/c") != 2 {
		t.Fatalf("root B was not bound read-only again: %q", f.h.log())
	}
	// Root A keeps the folder it was granted.
	if f.index("bind "+ShareMount+"/root0/other /Users/dev/a/other") < 0 {
		t.Fatal("the grant was lost")
	}
	// A root with no mount at all is at fault too.
	if topIsReadOnly(nil) {
		t.Fatal("no mount counted as read-only")
	}
	// A root that is writable as a whole is not.
	if got := auditRoots(leaky, []proto.DirectRoot{{Subpath: "root1", MountPath: "/Users/dev/b/c"}}, []string{"/Users/dev/b/c"}, log, false); len(got) != 0 {
		t.Fatalf("a writable root was reported: %v", got)
	}
}

func TestParseMountOptionsReadsEveryMountAtThePath(t *testing.T) {
	data := "30 20 0:25 /root0 /Users/dev/a rw,relatime shared:1 - virtiofs share rw\n" +
		"31 30 0:25 /root0 /Users/dev/a ro,nosuid,nodev - virtiofs share rw\n" +
		"32 20 0:25 /root1 /Users/dev/b rw,relatime - virtiofs share rw\n"
	a := parseMountOptions(data, "/Users/dev/a")
	if len(a) != 2 || !topIsReadOnly(a) {
		t.Fatalf("a: %q", a)
	}
	if b := parseMountOptions(data, "/Users/dev/b"); len(b) != 1 || topIsReadOnly(b) {
		t.Fatalf("b: %q", b)
	}
	if c := parseMountOptions(data, "/Users/dev/c"); len(c) != 0 {
		t.Fatalf("c: %q", c)
	}
}
