package run

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// fakeHost records what configure asks of the kernel. The share's folders are
// real folders under base, so the discovery reads a real tree.
type fakeHost struct {
	base string // stands for the share's workspace folder

	mu       sync.Mutex
	calls    []string
	mountErr error
	bindErr  error
}

func (h *fakeHost) record(format string, args ...any) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.calls = append(h.calls, fmt.Sprintf(format, args...))
}

func (h *fakeHost) Mount(source, target, fstype string, flags MountFlags) error {
	h.record("mount %s %s %s %s", source, target, fstype, flags)
	return h.mountErr
}

func (h *fakeHost) Bind(source, target string) error {
	h.record("bind %s %s", source, target)
	return h.bindErr
}

func (h *fakeHost) MkdirAll(p string, mode fs.FileMode) error {
	h.record("mkdirall %s %04o", p, mode)
	return nil
}

func (h *fakeHost) MkdirOwned(p string, mode fs.FileMode, uid, gid int) error {
	h.record("mkdir %s %04o %d:%d", p, mode, uid, gid)
	return nil
}

// real maps a path of the share to the temporary tree.
func (h *fakeHost) real(p string) string {
	return filepath.Join(h.base, strings.TrimPrefix(p, ShareMount+"/workspace"))
}

func (h *fakeHost) ReadDir(p string) ([]fs.DirEntry, error) { return os.ReadDir(h.real(p)) }

func (h *fakeHost) IsDir(p string) (bool, error) {
	st, err := os.Lstat(h.real(p))
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return st.IsDir(), nil
}

func nolog(string, ...any) {}

// BindLocal is the fake of the bind onto a folder resolved without following
// a link: each component of rel is looked at with Lstat, and a link, a file or
// an absent folder is skipped. Nothing below base is followed.
func (h *fakeHost) BindLocal(root, rel string, create bool, local string, uid, gid int) error {
	cur := h.base
	comps := strings.Split(rel, "/")
	for i, c := range comps {
		cur = filepath.Join(cur, c)
		st, err := os.Lstat(cur)
		if errors.Is(err, fs.ErrNotExist) && create && i == len(comps)-1 {
			h.record("mkdirall %s 0755", path.Join(root, rel))
			if err := os.Mkdir(cur, 0o755); err != nil {
				return err
			}
			continue
		}
		if errors.Is(err, fs.ErrNotExist) {
			return fmt.Errorf("%w: %s absent", ErrSkipTarget, rel)
		}
		if err != nil {
			return err
		}
		if !st.IsDir() {
			return fmt.Errorf("%w: %s", ErrSkipTarget, rel)
		}
	}
	h.record("mkdir %s %04o %d:%d", local, 0o755, uid, gid)
	h.record("bind %s %s", local, path.Join(root, rel))
	return nil
}

func (h *fakeHost) log() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.calls...)
}

func mkdirs(t *testing.T, base string, dirs ...string) {
	t.Helper()
	for _, d := range dirs {
		if err := os.MkdirAll(filepath.Join(base, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
}

func testConfigure(home string) proto.ConfigureRun {
	return proto.ConfigureRun{
		RunID:            "run1",
		FilesystemMode:   proto.FilesystemModeIsolated,
		ShareTag:         proto.ShareTagValue,
		MountPath:        "/Users/dev/proj",
		WorkspaceSubpath: proto.WorkspaceSubpathValue,
		GuestUser:        proto.GuestUser{Name: "agent", UID: int64(os.Getuid()), GID: int64(os.Getgid()), Home: home},
		WorkingFolder:    "/Users/dev/proj/sub",
		Environment:      map[string]string{},
		Argv:             []string{"/bin/true"},
		VMLocalFolders:   []string{},
		HomeFiles:        []proto.HomeFile{},
	}
}

func TestConfigureMountsTheShareAndBindsTheProject(t *testing.T) {
	h := &fakeHost{base: t.TempDir()}
	m := testConfigure(t.TempDir())
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"mkdirall /mnt/share 0755",
		"mount share /mnt/share virtiofs nosuid,nodev",
		"mkdirall /Users/dev/proj 0755",
		"bind /mnt/share/workspace /Users/dev/proj",
	}
	if got := h.log(); !reflect.DeepEqual(got, want) {
		t.Fatalf("calls\n%q\nwant\n%q", got, want)
	}
}

func TestConfigureStopsAtTheFirstFailure(t *testing.T) {
	h := &fakeHost{base: t.TempDir(), mountErr: errors.New("no such device")}
	if err := configure(h, testConfigure(t.TempDir()), nolog); err == nil || !strings.Contains(err.Error(), "mount the share") {
		t.Fatalf("error %v", err)
	}
	for _, c := range h.log() {
		if strings.HasPrefix(c, "bind") {
			t.Fatalf("bound after a failed mount: %v", h.log())
		}
	}
}

func TestVMLocalDiscoveryDepthAndNames(t *testing.T) {
	base := t.TempDir()
	mkdirs(t, base,
		"node_modules/dep/node_modules", // under a target: hidden by it
		"a/node_modules",                // level 2
		"a/b/node_modules",              // level 3
		"a/b/c/node_modules",            // level 4: too deep
		"a/b/c/d/target",                // too deep
		"packages/x/.venv",              // level 3
		"packages/x/src",
		"other/target", // "target" is not in this list
		"src/lib",
		"deep/er/est/node_modules", // level 4
	)
	// A link named like a dependency folder is never bound over.
	if err := os.Symlink("/etc", filepath.Join(base, "a", ".venv")); err != nil {
		t.Fatal(err)
	}
	// A file with the name is not a folder.
	if err := os.WriteFile(filepath.Join(base, "src", "node_modules"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	h := &fakeHost{base: base}
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"node_modules", ".venv"}
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	var binds []string
	for _, c := range h.log() {
		if strings.HasPrefix(c, "bind /var/lib/aviary/local/") {
			binds = append(binds, strings.Fields(c)[2])
		}
	}
	want := []string{
		"/Users/dev/proj/.venv", // absent at the root: made, then bound
		"/Users/dev/proj/a/b/node_modules",
		"/Users/dev/proj/a/node_modules",
		"/Users/dev/proj/node_modules",
		"/Users/dev/proj/packages/x/.venv",
	}
	slices.Sort(want)
	if !reflect.DeepEqual(binds, want) {
		t.Fatalf("binds\n%q\nwant\n%q", binds, want)
	}
}

// Making a mount point is a write to the share: only for names at the root.
func TestOnlyRootLevelVMLocalFoldersAreMadeWhenAbsent(t *testing.T) {
	base := t.TempDir()
	mkdirs(t, base, "pkg")
	h := &fakeHost{base: base}
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"node_modules", "pkg/target", "pkg/sub/node_modules"}
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	var made []string
	for _, c := range h.log() {
		if strings.HasPrefix(c, "mkdirall /Users/dev/proj/") {
			made = append(made, c)
		}
	}
	if want := []string{"mkdirall /Users/dev/proj/node_modules 0755"}; !reflect.DeepEqual(made, want) {
		t.Fatalf("made %q, want %q", made, want)
	}
	for _, c := range h.log() {
		if strings.HasPrefix(c, "bind") && (strings.Contains(c, "pkg/target") || strings.Contains(c, "pkg/sub")) {
			t.Errorf("an absent folder below the root was bound: %s", c)
		}
	}
}

func TestVMLocalFoldersAreOwnedByTheUserAndNumbered(t *testing.T) {
	base := t.TempDir()
	mkdirs(t, base, "node_modules", "a/node_modules")
	h := &fakeHost{base: base}
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"node_modules"}
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	log := strings.Join(h.log(), "\n")
	owner := fmt.Sprintf("%d:%d", os.Getuid(), os.Getgid())
	for _, want := range []string{
		"mkdirall /var/lib/aviary/local 0755",
		"mkdir " + localFolder("a/node_modules") + " 0755 " + owner,
		"mkdir " + localFolder("node_modules") + " 0755 " + owner,
		"bind " + localFolder("a/node_modules") + " /Users/dev/proj/a/node_modules",
		"bind " + localFolder("node_modules") + " /Users/dev/proj/node_modules",
	} {
		if !strings.Contains(log, want) {
			t.Errorf("missing %q in\n%s", want, log)
		}
	}
}

func TestMountPathThatCoversTheSystemIsRefused(t *testing.T) {
	for _, p := range []string{
		"/", "/etc", "/etc/x", "/usr", "/usr/src/app", "/proc", "/sys/kernel", "/dev", "/run/x",
		"/mnt/share", "/mnt/share/x", "/mnt", "/var/lib/aviary", localFolder("a/node_modules"), "/var/lib", "/var",
		"/home/agent", "/home/agent/proj", "/home",
	} {
		h := &fakeHost{base: t.TempDir()}
		m := testConfigure("/home/agent")
		m.MountPath, m.WorkingFolder = p, p
		if p == "/" {
			// proto refuses "/" itself; this checks the guest does too.
			if err := checkMountPath(p, "/home/agent"); err == nil {
				t.Errorf("%q accepted", p)
			}
			continue
		}
		if err := configure(h, m, nolog); err == nil {
			t.Errorf("%q accepted", p)
		}
		if len(h.log()) != 0 {
			t.Errorf("%q: the kernel was touched: %v", p, h.log())
		}
	}
	for _, p := range []string{"/Users/dev/proj", "/work", "/srv/app", "/usrlocal"} {
		if err := checkMountPath(p, "/home/agent"); err != nil {
			t.Errorf("%q refused: %v", p, err)
		}
	}
}

func TestWithinIsByWholeComponents(t *testing.T) {
	if within("/usrlocal", "/usr") || !within("/usr/x", "/usr") || !within("/usr", "/usr") {
		t.Fatal("within")
	}
}

func binds(h *fakeHost) []string {
	var out []string
	for _, c := range h.log() {
		if strings.HasPrefix(c, "bind /var/lib/aviary/local/") {
			out = append(out, strings.Fields(c)[2])
		}
	}
	return out
}

// A link named like a VM-local folder, in the place where the folder would
// be made, is skipped; nothing is made or bound.
func TestALinkInTheCreatePlaceIsSkippedNotBoundOver(t *testing.T) {
	base := t.TempDir()
	if err := os.Symlink("/etc", filepath.Join(base, "node_modules")); err != nil {
		t.Fatal(err)
	}
	h := &fakeHost{base: base}
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"node_modules"}
	var logged []string
	if err := configure(h, m, func(f string, a ...any) { logged = append(logged, fmt.Sprintf(f, a...)) }); err != nil {
		t.Fatal(err)
	}
	if b := binds(h); len(b) != 0 {
		t.Fatalf("bound over a link: %q", b)
	}
	if len(logged) != 1 || !strings.Contains(logged[0], "skipped") {
		t.Fatalf("log %q", logged)
	}
}

// A link in a parent of a slash entry is not followed.
func TestALinkInAParentIsSkipped(t *testing.T) {
	base := t.TempDir()
	if err := os.Symlink("/usr", filepath.Join(base, "x")); err != nil {
		t.Fatal(err)
	}
	h := &fakeHost{base: base}
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"x/lib/node_modules"}
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	if b := binds(h); len(b) != 0 {
		t.Fatalf("bound through a link: %q", b)
	}
}

// A plain file named like a VM-local folder does not fail the run.
func TestAPlainFileNamedTargetIsSkipped(t *testing.T) {
	base := t.TempDir()
	if err := os.WriteFile(filepath.Join(base, "target"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	mkdirs(t, base, "node_modules")
	h := &fakeHost{base: base}
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"target", "node_modules"}
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	if b, want := binds(h), []string{"/Users/dev/proj/node_modules"}; !reflect.DeepEqual(b, want) {
		t.Fatalf("binds %q, want %q", b, want)
	}
}

// The prune compares by components with every kept target.
func TestPruneOfNestedTargetsComparesWithEveryKeptTarget(t *testing.T) {
	base := t.TempDir()
	mkdirs(t, base, "a/x", "a-b")
	got, err := planVMLocal(&fakeHost{base: base}, ShareMount+"/workspace", []string{"a", "a-b", "a/x"})
	if err != nil {
		t.Fatal(err)
	}
	var rels []string
	for _, g := range got {
		rels = append(rels, g.rel)
	}
	if want := []string{"a", "a-b"}; !reflect.DeepEqual(rels, want) {
		t.Fatalf("targets %q, want %q", rels, want)
	}
}

// A host that cannot bind without following links refuses VM-local folders.
type plainHost struct{ *fakeHost }

func (plainHost) BindLocal() {}

func TestAHostWithoutBindLocalRefusesTargets(t *testing.T) {
	m := testConfigure(t.TempDir())
	m.VMLocalFolders = []string{"node_modules"}
	var h Host = plainHost{&fakeHost{base: t.TempDir()}}
	if err := configure(h, m, nolog); err == nil {
		t.Fatal("accepted")
	}
}
