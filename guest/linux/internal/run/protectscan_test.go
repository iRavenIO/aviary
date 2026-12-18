package run

import (
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// scanHost is a Host and a Protector over a real temporary tree: a guest path
// p is base+p. Every mount call is recorded; nothing is mounted.
type scanHost struct {
	base string

	mu     sync.Mutex
	calls  []string
	mounts map[string]bool
	// hidden are the root paths whose content shows only after the bind, as
	// a share's folder does.
	hidden map[string]bool
}

func (h *scanHost) real(p string) string { return filepath.Join(h.base, p) }
func (h *scanHost) record(format string, args ...any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.calls = append(h.calls, fmt.Sprintf(format, args...))
}
func (h *scanHost) log() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return slices.Clone(h.calls)
}
func (h *scanHost) Mount(s, t, ft string, f MountFlags) error {
	h.record("mount %s %s", s, t)
	return nil
}
func (h *scanHost) Bind(s, t string) error {
	h.record("bind %s %s", s, t)
	h.mu.Lock()
	h.addMount(t)
	delete(h.hidden, t)
	h.mu.Unlock()
	return nil
}
func (h *scanHost) addMount(t string) {
	if h.mounts == nil {
		h.mounts = map[string]bool{}
	}
	h.mounts[t] = true
}
func (h *scanHost) isHidden(p string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.hidden[p]
}
func (h *scanHost) hide(m proto.ConfigureRun) {
	h.hidden = map[string]bool{}
	for _, r := range m.DirectRoots {
		h.hidden[r.MountPath] = true
	}
}
func (h *scanHost) MkdirAll(p string, mode fs.FileMode) error {
	h.record("mkdirall %s %04o", p, mode)
	return nil
}
func (h *scanHost) MkdirOwned(string, fs.FileMode, int, int) error { return nil }
func (h *scanHost) ReadDir(p string) ([]fs.DirEntry, error) {
	if h.isHidden(p) {
		return nil, nil
	}
	return os.ReadDir(h.real(p))
}
func (h *scanHost) IsDir(p string) (bool, error) {
	st, err := os.Lstat(h.real(p))
	return err == nil && st.IsDir(), nil
}
func (h *scanHost) Lookup(p string) (pathKind, error) {
	if h.isHidden(p) {
		return pathFolder, nil
	}
	st, err := os.Lstat(h.real(p))
	switch {
	case err != nil:
		return pathMissing, nil
	case st.Mode()&fs.ModeSymlink != 0:
		return pathLink, nil
	case st.IsDir():
		return pathFolder, nil
	}
	return pathOther, nil
}
func (h *scanHost) LinkNames(string) ([]string, error) { return nil, nil }
func (h *scanHost) Readlink(p string) (string, error)  { return os.Readlink(h.real(p)) }
func (h *scanHost) MakePrivate(p string) error         { h.record("private %s", p); return nil }
func (h *scanHost) BindReadOnly(s, t string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if s != t {
		// A read-only bind of the share's folder onto a root (desktop SSH
		// plan, 9.4); the folder shows its content after it.
		h.calls = append(h.calls, fmt.Sprintf("robind %s %s", s, t))
		delete(h.hidden, t)
	} else {
		h.calls = append(h.calls, fmt.Sprintf("ro %s", t))
	}
	h.addMount(t)
	return nil
}
func (h *scanHost) Unmount(t string) error { h.record("unmount %s", t); return nil }
func (h *scanHost) MountPoints() (map[string]bool, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return maps.Clone(h.mounts), nil
}

func (h *scanHost) mk(t *testing.T, paths ...string) {
	t.Helper()
	for _, p := range paths {
		full := h.real(p)
		if strings.HasSuffix(p, "/") {
			if err := os.MkdirAll(full, 0o755); err != nil {
				t.Fatal(err)
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func (h *scanHost) ro() []string {
	var out []string
	for _, c := range h.log() {
		if rest, ok := strings.CutPrefix(c, "ro "); ok {
			out = append(out, rest)
		}
	}
	return out
}

const scanRoot0 = "/Users/dev/a"

func rootsConfigure(t *testing.T, roots ...string) proto.ConfigureRun {
	m := testConfigure(t.TempDir())
	m.FilesystemMode = proto.FilesystemModeDirect
	m.VMLocalFolders = nil
	for i, r := range roots {
		m.DirectRoots = append(m.DirectRoots, proto.DirectRoot{Subpath: proto.DirectRootSubpath(i), MountPath: r})
	}
	m.MountPath = roots[0]
	m.WorkingFolder = roots[0]
	m.ProtectedPaths = []string{".git/hooks", ".git/config", ".claude"}
	if err := m.Validate(); err != nil {
		t.Fatal(err)
	}
	return m
}

func newScanHost(t *testing.T) *scanHost {
	h := &scanHost{base: t.TempDir()}
	h.mk(t, ShareMount+"/root0/", ShareMount+"/root1/")
	return h
}

func collect() (*[]string, func(string, ...any)) {
	var lines []string
	var mu sync.Mutex
	return &lines, func(f string, a ...any) {
		mu.Lock()
		defer mu.Unlock()
		lines = append(lines, fmt.Sprintf(f, a...))
	}
}

func TestDirectRootsBindInOrderReadOnly(t *testing.T) {
	h := newScanHost(t)
	m := rootsConfigure(t, scanRoot0, "/Users/dev/b/c")
	m.ProtectedPaths = nil
	_, log := collect()
	if _, err := setUpFiles(h, m, log); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"mkdirall " + ShareMount + " 0755",
		"mount " + proto.ShareTagValue + " " + ShareMount,
		"private " + ShareMount,
		"mkdirall " + scanRoot0 + " 0755",
		"robind " + ShareMount + "/root0 " + scanRoot0,
		"private " + scanRoot0,
		"mkdirall /Users/dev/b/c 0755",
		"robind " + ShareMount + "/root1 /Users/dev/b/c",
		"private /Users/dev/b/c",
	}
	if got := h.log(); !slices.Equal(got, want) {
		t.Fatalf("calls\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

// Negative: a mount path that is a link, or a folder with something in it, is
// refused before any bind, so the bind never hides what the image holds.
func TestDirectRootsRefuseLinkAndNonEmptyFolder(t *testing.T) {
	for name, prep := range map[string]func(*testing.T, *scanHost){
		"link": func(t *testing.T, h *scanHost) {
			h.mk(t, "/Users/dev/")
			if err := os.Symlink("/etc", h.real("/Users/dev/b")); err != nil {
				t.Fatal(err)
			}
		},
		"non-empty folder": func(t *testing.T, h *scanHost) { h.mk(t, "/Users/dev/b/file") },
		"a file":           func(t *testing.T, h *scanHost) { h.mk(t, "/Users/dev/b") },
	} {
		h := newScanHost(t)
		prep(t, h)
		m := rootsConfigure(t, scanRoot0, "/Users/dev/b")
		_, log := collect()
		if _, err := setUpFiles(h, m, log); err == nil {
			t.Fatalf("%s: accepted", name)
		}
		for _, c := range h.log() {
			if strings.HasPrefix(c, "bind "+ShareMount+"/root") || strings.HasPrefix(c, "robind "+ShareMount+"/root") {
				t.Fatalf("%s: a root was bound before the refusal: %s", name, c)
			}
		}
	}
	// An empty folder is accepted.
	h := newScanHost(t)
	h.mk(t, "/Users/dev/b/")
	_, log := collect()
	if _, err := setUpFiles(h, rootsConfigure(t, scanRoot0, "/Users/dev/b"), log); err != nil {
		t.Fatal(err)
	}
}

// Negative: a failed bind takes the earlier ones off, so none is left half
// done.
type bindFails struct {
	*scanHost
	on string
}

func (h bindFails) Bind(s, t string) error {
	if t == h.on {
		return fmt.Errorf("denied")
	}
	return h.scanHost.Bind(s, t)
}

func (h bindFails) BindReadOnly(s, t string) error {
	if t == h.on {
		return fmt.Errorf("denied")
	}
	return h.scanHost.BindReadOnly(s, t)
}

func TestDirectRootsUndoOnFailure(t *testing.T) {
	h := bindFails{newScanHost(t), "/Users/dev/b"}
	_, log := collect()
	if _, err := setUpFiles(h, rootsConfigure(t, scanRoot0, "/Users/dev/b"), log); err == nil {
		t.Fatal("accepted")
	}
	if !slices.Contains(h.log(), "unmount "+scanRoot0) {
		t.Fatalf("the first root was not taken off: %q", h.log())
	}
}

// Negative: the guest checks the roots again as root, whatever the decoder said.
func TestDirectRootsRefusedAtMountTime(t *testing.T) {
	for name, edit := range map[string]func(*proto.ConfigureRun){
		"not below /Users/": func(m *proto.ConfigureRun) { m.DirectRoots[1].MountPath = "/etc/x" },
		"overlap":           func(m *proto.ConfigureRun) { m.DirectRoots[1].MountPath = scanRoot0 + "/in" },
		"sub-folder":        func(m *proto.ConfigureRun) { m.DirectRoots[1].Subpath = "../x" },
		"unclean":           func(m *proto.ConfigureRun) { m.DirectRoots[1].MountPath = "/Users/dev/../../etc" },
	} {
		h := newScanHost(t)
		m := rootsConfigure(t, scanRoot0, "/Users/dev/b")
		edit(&m)
		_, log := collect()
		if _, err := setUpDirectRoots(h, m, log); err == nil {
			t.Fatalf("%s: accepted", name)
		}
		if slices.ContainsFunc(h.log(), func(c string) bool { return strings.HasPrefix(c, "bind ") || strings.HasPrefix(c, "robind ") }) {
			t.Fatalf("%s: bound before the refusal: %q", name, h.log())
		}
	}
}

func TestScanFindsReposAndSettingsAndSkips(t *testing.T) {
	h := newScanHost(t)
	r := scanRoot0
	h.mk(t,
		r+"/.git/hooks/pre-commit", r+"/.git/config", // the root itself
		r+"/x/y/repo/.git/hooks/h", r+"/x/y/repo/.git/config",
		r+"/x/y/repo/.git/objects/zz/.git/hooks/h", // inside .git: never entered
		r+"/notes/.claude/settings.json",           // settings folder, no repo
		r+"/node_modules/pkg/.git/hooks/h",         // skipped
		r+"/d1/d2/d3/d4/d5/d6/deep/.git/hooks/h",   // depth 8: too deep
		r+"/d1/d2/d3/d4/d5/d6r/.git/hooks/h",       // depth 6: found
		r+"/mnt1/other/.git/hooks/h",               // a mount point of something else
		r+"/real/.git/hooks/h",
	)
	if err := os.Symlink(h.real(r+"/real"), h.real(r+"/linked")); err != nil {
		t.Fatal(err)
	}
	h.mounts = map[string]bool{r + "/mnt1": true}
	m := rootsConfigure(t, r, "/Users/dev/b")
	h.hide(m)
	lines, log := collect()
	if _, err := setUpFiles(h, m, log); err != nil {
		t.Fatal(err)
	}
	ro := h.ro()
	for _, want := range []string{
		r + "/.git/hooks", r + "/.git/config",
		r + "/x/y/repo/.git/hooks", r + "/x/y/repo/.git/config",
		r + "/notes/.claude",
		r + "/d1/d2/d3/d4/d5/d6r/.git/hooks",
		r + "/real/.git/hooks",
	} {
		if !slices.Contains(ro, want) {
			t.Errorf("not read-only: %s (got %q)", want, ro)
		}
	}
	for _, bad := range []string{"/node_modules/", "/deep/", "/mnt1/", "/linked/", "/objects/"} {
		for _, c := range ro {
			if strings.Contains(c, bad) {
				t.Errorf("a path that is skipped was protected: %s", c)
			}
		}
	}
	// One line per pass, with counts, not one per entry.
	var passLines int
	for _, l := range *lines {
		if strings.HasPrefix(l, "protect scan:") {
			passLines++
		}
	}
	if passLines != 1 {
		t.Fatalf("log lines %q", *lines)
	}
}

func TestScanPicksUpANewRepoAndSkipsProtectedOnes(t *testing.T) {
	h := newScanHost(t)
	r := scanRoot0
	h.mk(t, r+"/one/.git/hooks/h")
	m := rootsConfigure(t, r)
	h.hide(m)
	_, log := collect()
	pr, err := setUpFiles(h, m, log)
	if err != nil || pr == nil || pr.scan == nil {
		t.Fatalf("%v %v", pr, err)
	}
	before := len(h.ro())
	if err := pr.scan.pass(); err != nil { // nothing new: no call at all
		t.Fatal(err)
	}
	if len(h.ro()) != before {
		t.Fatalf("a protected folder was bound again: %q", h.ro())
	}
	h.mk(t, r+"/two/.git/hooks/h", r+"/two/.git/config", r+"/one/.claude/s.json", r+"/one/.git/config")
	if err := pr.scan.pass(); err != nil {
		t.Fatal(err)
	}
	ro := h.ro()
	for _, want := range []string{r + "/two/.git/hooks", r + "/two/.git/config", r + "/one/.claude", r + "/one/.git/config"} {
		if !slices.Contains(ro, want) {
			t.Errorf("not picked up: %s (%q)", want, ro)
		}
	}
	// The folder bound onto itself before is not bound again on top of the
	// read-only binds below it.
	count := 0
	for _, c := range h.log() {
		if c == "bind "+r+"/one/.git "+r+"/one/.git" {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("%s/one/.git was bound onto itself %d times", r, count)
	}
}

func TestScanCapStopsAddingAndLogsOnce(t *testing.T) {
	h := newScanHost(t)
	r := scanRoot0
	m := rootsConfigure(t, r)
	m.ProtectedPaths = []string{".claude"}
	h.hide(m)
	for i := range 30 {
		h.mk(t, fmt.Sprintf("%s/p%02d/.claude/s", r, i))
	}
	lines, log := collect()
	sc, err := newRootScan(h, h, m, log)
	if err != nil {
		t.Fatal(err)
	}
	// A cap lower than the number of folders; the constant is the limit.
	sc.total = MaxScanEntries - 5
	delete(h.hidden, r)
	if err := sc.pass(); err != nil {
		t.Fatal(err)
	}
	if err := sc.pass(); err != nil {
		t.Fatal(err)
	}
	if sc.total != MaxScanEntries {
		t.Fatalf("total %d", sc.total)
	}
	if got := len(h.ro()); got != 10 { // 5 entries in 2 views
		t.Fatalf("%d read-only binds past the cap", got)
	}
	n := 0
	for _, l := range *lines {
		if strings.Contains(l, "no more are added") {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("cap line logged %d times: %q", n, *lines)
	}
}

func TestScanGoroutineStopsWithContext(t *testing.T) {
	h := newScanHost(t)
	m := rootsConfigure(t, scanRoot0)
	_, log := collect()
	sc, err := newRootScan(h, h, m, log)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { sc.run(ctx, time.Millisecond); close(done) }()
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the scan did not stop")
	}
}

func TestParseMountPoints(t *testing.T) {
	got := parseMountPoints("36 35 98:0 /mnt1 /Users/dev/a\\040b rw,noatime - ext3 /dev/root rw\n1 2 3:4 / / rw - x y z\n")
	if !got["/Users/dev/a b"] || !got["/"] || len(got) != 2 {
		t.Fatalf("%v", got)
	}
}

func TestScrubMCPOAuthEmptiesOnlyTheTokens(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, ".claude")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, ".credentials.json")
	in := `{"claudeAiOauth":{"accessToken":"keep-a","refreshToken":"keep-r"},` +
		`"mcpOAuth":{"s1":{"serverName":"s1","accessToken":"A1","refreshToken":"R1","expiresAt":5},` +
		`"s2":{"accessToken":"A2","scope":"x"}},"other":[1,2]}`
	if err := os.WriteFile(file, []byte(in), 0o600); err != nil {
		t.Fatal(err)
	}
	changed, err := scrubMCPOAuth(home, os.Getuid(), os.Getgid())
	if err != nil || !changed {
		t.Fatalf("%v %v", changed, err)
	}
	data, _ := os.ReadFile(file)
	var got map[string]any
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"A1", "R1", "A2"} {
		if strings.Contains(string(data), secret) {
			t.Fatalf("%s is still in the file", secret)
		}
	}
	oauth := got["claudeAiOauth"].(map[string]any)
	if oauth["accessToken"] != "keep-a" || oauth["refreshToken"] != "keep-r" {
		t.Fatalf("the sign-in was changed: %v", oauth)
	}
	s1 := got["mcpOAuth"].(map[string]any)["s1"].(map[string]any)
	if s1["accessToken"] != "" || s1["refreshToken"] != "" || s1["serverName"] != "s1" || s1["expiresAt"] != float64(5) {
		t.Fatalf("s1: %v", s1)
	}
	s2 := got["mcpOAuth"].(map[string]any)["s2"].(map[string]any)
	if s2["accessToken"] != "" || s2["scope"] != "x" {
		t.Fatalf("s2: %v", s2)
	}
	if got["other"] == nil {
		t.Fatal("another key was lost")
	}
	st, _ := os.Stat(file)
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", st.Mode())
	}
	if _, err := os.Stat(file + ".aviary-tmp"); err == nil {
		t.Fatal("the temporary file is left")
	}
	// Nothing left to empty: no rewrite.
	if changed, err := scrubMCPOAuth(home, os.Getuid(), os.Getgid()); err != nil || changed {
		t.Fatalf("second pass: %v %v", changed, err)
	}
}

// Negative: a link in place of the file, or one that leads out of the home, is
// never followed, so the scrub cannot be turned into a read or a write of
// another file.
func TestScrubMCPOAuthDoesNotFollowLinks(t *testing.T) {
	outside := t.TempDir()
	secret := filepath.Join(outside, "victim.json")
	body := `{"mcpOAuth":{"s":{"accessToken":"X"}}}`
	if err := os.WriteFile(secret, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	// The file is a link to a file outside the home.
	home := t.TempDir()
	if err := os.MkdirAll(filepath.Join(home, ".claude"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secret, filepath.Join(home, CredentialsFile)); err != nil {
		t.Fatal(err)
	}
	if changed, err := scrubMCPOAuth(home, os.Getuid(), os.Getgid()); changed || err == nil {
		t.Fatalf("a link was followed: %v %v", changed, err)
	}
	// The folder is a link out of the home.
	home2 := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(home2, ".claude")); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(secret, filepath.Join(outside, ".credentials.json")); err != nil {
		t.Fatal(err)
	}
	if changed, err := scrubMCPOAuth(home2, os.Getuid(), os.Getgid()); changed || err == nil {
		t.Fatalf("a folder link out of the home was followed: %v %v", changed, err)
	}
	data, _ := os.ReadFile(filepath.Join(outside, ".credentials.json"))
	if string(data) != body {
		t.Fatalf("the file outside the home was changed: %s", data)
	}
}

func TestScrubMCPOAuthLeavesOtherFilesAlone(t *testing.T) {
	for name, in := range map[string]string{
		"no mcpOAuth":  `{"claudeAiOauth":{"accessToken":"keep"}}`,
		"empty tokens": `{"mcpOAuth":{"s":{"accessToken":"","refreshToken":""}}}`,
		"not json":     `not json`,
	} {
		home := t.TempDir()
		_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o700)
		file := filepath.Join(home, CredentialsFile)
		_ = os.WriteFile(file, []byte(in), 0o600)
		changed, _ := scrubMCPOAuth(home, os.Getuid(), os.Getgid())
		data, _ := os.ReadFile(file)
		if changed || string(data) != in {
			t.Fatalf("%s: changed %v, file %s", name, changed, data)
		}
	}
	if changed, err := scrubMCPOAuth(t.TempDir(), os.Getuid(), os.Getgid()); changed || err != nil {
		t.Fatalf("no file: %v %v", changed, err)
	}
}

// Negative (review finding 2): the first root holds more folders than the
// budget; the second root is scanned all the same, and the first is reported
// as incomplete, not as done.
func TestScanBudgetIsPerRootAndTruncationIsReported(t *testing.T) {
	h := newScanHost(t)
	a, b := scanRoot0, "/Users/dev/b"
	for i := range 12 {
		h.mk(t, fmt.Sprintf("%s/d%02d/", a, i))
	}
	h.mk(t, b+"/proj/.git/hooks/h")
	m := rootsConfigure(t, a, b)
	h.hide(m)
	lines, log := collect()
	sc, err := newRootScan(h, h, m, log)
	if err != nil {
		t.Fatal(err)
	}
	sc.dirBudget = 5
	delete(h.hidden, a)
	delete(h.hidden, b)
	if err := sc.pass(); err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(h.ro(), b+"/proj/.git/hooks") {
		t.Fatalf("the second root was not scanned: %q", h.ro())
	}
	if inc := sc.Incomplete(); !slices.Equal(inc, []string{a}) {
		t.Fatalf("incomplete %q", inc)
	}
	if !slices.ContainsFunc(*lines, func(l string) bool { return strings.Contains(l, "INCOMPLETE") && strings.Contains(l, a) }) {
		t.Fatalf("log %q", *lines)
	}
	// With room enough, the root is complete.
	sc.dirBudget = 100
	if err := sc.pass(); err != nil || len(sc.Incomplete()) != 0 {
		t.Fatalf("%v %q", err, sc.Incomplete())
	}
}

func TestScanSkipsPackageFolders(t *testing.T) {
	h := newScanHost(t)
	r := scanRoot0
	h.mk(t, r+"/Photos.photoslibrary/x/.git/hooks/h", r+"/Tool.app/y/.git/hooks/h", r+"/ok/.git/hooks/h")
	m := rootsConfigure(t, r)
	h.hide(m)
	_, log := collect()
	sc, _ := newRootScan(h, h, m, log)
	delete(h.hidden, r)
	if err := sc.pass(); err != nil {
		t.Fatal(err)
	}
	for _, c := range h.ro() {
		if strings.Contains(c, ".photoslibrary") || strings.Contains(c, ".app/") {
			t.Fatalf("a package folder was scanned: %s", c)
		}
	}
	if !slices.Contains(h.ro(), r+"/ok/.git/hooks") {
		t.Fatalf("%q", h.ro())
	}
}

// Review finding 7: a bind that went away (the Mac renamed a folder on the
// path) is made again when the name is back.
func TestScanProtectsAgainWhenABindIsGone(t *testing.T) {
	h := newScanHost(t)
	r := scanRoot0
	h.mk(t, r+"/repo/.git/hooks/h", r+"/repo/.git/config")
	m := rootsConfigure(t, r)
	h.hide(m)
	_, log := collect()
	pr, err := setUpFiles(h, m, log)
	if err != nil {
		t.Fatal(err)
	}
	count := func() int {
		n := 0
		for _, c := range h.ro() {
			if c == r+"/repo/.git/hooks" {
				n++
			}
		}
		return n
	}
	if count() != 1 {
		t.Fatalf("%q", h.ro())
	}
	if err := pr.scan.pass(); err != nil || count() != 1 {
		t.Fatalf("a bind that is still there was made again: %d %v", count(), err)
	}
	// The kernel detached the binds below repo/.git.
	h.mu.Lock()
	delete(h.mounts, r+"/repo/.git")
	delete(h.mounts, r+"/repo/.git/hooks")
	delete(h.mounts, r+"/repo/.git/config")
	h.mu.Unlock()
	if err := pr.scan.pass(); err != nil {
		t.Fatal(err)
	}
	if count() != 2 {
		t.Fatalf("not protected again: %q", h.ro())
	}
	if !slices.Contains(h.ro(), r+"/repo/.git/config") {
		t.Fatalf("%q", h.ro())
	}
}

// Review finding 6: the scrub runs for a run with SSH and no shared folder,
// and a token written later is emptied without waiting for a long interval.
func TestSSHRunScrubsPluginTokensWithoutRoots(t *testing.T) {
	home := t.TempDir()
	r := New(Config{ScanInterval: 20 * time.Millisecond})
	m := proto.ConfigureRun{GuestUser: proto.GuestUser{Home: home, UID: int64(os.Getuid()), GID: int64(os.Getgid())},
		SSH: &proto.SSHConfig{AuthorizedKey: "ssh-ed25519 AAAA"}}
	stop := r.startRootWatchers(m, nil)
	defer stop()
	if err := os.MkdirAll(filepath.Join(home, ".claude"), 0o700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(home, CredentialsFile)
	if err := os.WriteFile(file, []byte(`{"mcpOAuth":{"s":{"accessToken":"SECRET"}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if data, _ := os.ReadFile(file); !strings.Contains(string(data), "SECRET") {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("the token was not emptied")
}

func TestScrubRefusesAHugeFile(t *testing.T) {
	home := t.TempDir()
	_ = os.MkdirAll(filepath.Join(home, ".claude"), 0o700)
	big := strings.Repeat("a", maxCredentialsBytes+10)
	file := filepath.Join(home, CredentialsFile)
	_ = os.WriteFile(file, []byte(`{"mcpOAuth":{"s":{"accessToken":"`+big+`"}}}`), 0o600)
	if changed, err := scrubMCPOAuth(home, os.Getuid(), os.Getgid()); changed || err == nil {
		t.Fatalf("%v %v", changed, err)
	}
}
