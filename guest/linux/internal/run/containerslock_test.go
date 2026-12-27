package run

import (
	"errors"
	"fmt"
	"io/fs"
	"sync"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// fakeProgram is one file of fakeContainerFS.
type fakeProgram struct {
	uid, gid int
	mode     fs.FileMode
	dir      bool
}

type fakeInfo struct {
	fs.FileInfo
	p *fakeProgram
}

func (i fakeInfo) IsDir() bool { return i.p.dir }

// fakeContainerFS is a file system in memory; it records every change.
type fakeContainerFS struct {
	mu        sync.Mutex
	files     map[string]*fakeProgram
	data      map[string][]byte
	log       []string
	failChmod string
	failWrite bool
}

func newFakeContainerFS(paths ...string) *fakeContainerFS {
	f := &fakeContainerFS{files: map[string]*fakeProgram{}, data: map[string][]byte{}}
	for _, p := range paths {
		// As the image has them: root's, and everyone may run them.
		f.files[p] = &fakeProgram{mode: 0o755}
	}
	return f
}

func (f *fakeContainerFS) Stat(path string) (fs.FileInfo, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	p, ok := f.files[path]
	if !ok {
		return nil, &fs.PathError{Op: "stat", Path: path, Err: fs.ErrNotExist}
	}
	return fakeInfo{p: p}, nil
}

func (f *fakeContainerFS) Chown(path string, uid, gid int) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.log = append(f.log, fmt.Sprintf("chown %s %d:%d", path, uid, gid))
	f.files[path].uid, f.files[path].gid = uid, gid
	return nil
}

func (f *fakeContainerFS) Chmod(path string, mode fs.FileMode) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if path == f.failChmod {
		return errors.New("read-only file system")
	}
	f.log = append(f.log, fmt.Sprintf("chmod %s %o", path, mode))
	f.files[path].mode = mode
	return nil
}

func (f *fakeContainerFS) ReadFile(path string) ([]byte, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	d, ok := f.data[path]
	if !ok {
		return nil, &fs.PathError{Op: "open", Path: path, Err: fs.ErrNotExist}
	}
	return append([]byte(nil), d...), nil
}

func (f *fakeContainerFS) WriteFileAtomic(path string, data []byte, mode fs.FileMode) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.failWrite {
		return errors.New("read-only file system")
	}
	f.log = append(f.log, fmt.Sprintf("write %s %o", path, mode))
	f.data[path] = append([]byte(nil), data...)
	return nil
}

func (f *fakeContainerFS) changes() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.log...)
}

// usedManager records the calls of the UserManager step.
type usedManager struct {
	mu    sync.Mutex
	calls []string
}

func (u *usedManager) ensure(uid int, name string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.calls = append(u.calls, fmt.Sprintf("%d %s", uid, name))
}

func (u *usedManager) list() []string {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]string(nil), u.calls...)
}

// containersRun configures and starts a runner with the fake file system;
// off sets containersOff.
func containersRun(t *testing.T, off bool, fsys *fakeContainerFS, programs []string) *usedManager {
	t.Helper()
	used := &usedManager{}
	e := newEnv(t, func(c *Config) {
		c.ContainerFS = fsys
		c.ContainerPrograms = programs
		c.UserManager = used.ensure
	})
	e.configure(func(m *proto.ConfigureRun) { m.ContainersOff = off }, sh(`exit 0`)...)
	if err := e.r.Start(pipes()); err != nil {
		t.Fatal(err)
	}
	e.connect().collect()
	e.agentExited()
	return used
}

// Security negative test: with containers off, the
// agent's user cannot run or read podman or docker, and the user's Podman
// socket is not started.
func TestContainersOffMakesProgramsRootOnlyAndSkipsTheSocket(t *testing.T) {
	programs := []string{"/usr/bin/podman", "/usr/bin/docker", "/usr/bin/absent"}
	fsys := newFakeContainerFS("/usr/bin/podman", "/usr/bin/docker")
	fsys.files["/usr/bin/docker"].uid = 1000 // not root's: the lock takes it back
	used := containersRun(t, true, fsys, programs)
	for _, p := range []string{"/usr/bin/podman", "/usr/bin/docker"} {
		f := fsys.files[p]
		if f.uid != 0 || f.gid != 0 || f.mode != 0o700 {
			t.Fatalf("%s is %d:%d %o, want 0:0 700", p, f.uid, f.gid, f.mode)
		}
	}
	if _, ok := fsys.files["/usr/bin/absent"]; ok {
		t.Fatal("a missing program was made")
	}
	if got := used.list(); len(got) != 0 {
		t.Fatalf("the user's Podman socket was started: %v", got)
	}
}

func TestContainersOnChangesNothing(t *testing.T) {
	programs := []string{"/usr/bin/podman", "/usr/bin/docker"}
	fsys := newFakeContainerFS(programs...)
	used := containersRun(t, false, fsys, programs)
	if got := fsys.changes(); len(got) != 0 {
		t.Fatalf("changes with containers on: %v", got)
	}
	if got := used.list(); len(got) != 1 {
		t.Fatalf("user manager calls %v, want one", got)
	}
}

// A failure to lock fails configure: no run with a program left usable.
func TestContainersOffFailsClosed(t *testing.T) {
	fsys := newFakeContainerFS("/usr/bin/podman")
	fsys.failChmod = "/usr/bin/podman"
	err := LockContainerPrograms(fsys, []string{"/usr/bin/podman"})
	if err == nil {
		t.Fatal("lock worked although chmod failed")
	}
	e := newEnv(t, func(c *Config) {
		c.ContainerFS = fsys
		c.ContainerPrograms = []string{"/usr/bin/podman"}
	})
	m := testConfigure(e.home)
	m.MountPath, m.WorkingFolder, m.ContainersOff = e.root, e.root, true
	if err := e.r.Configure(m); err == nil {
		t.Fatal("configure worked although the lock failed")
	}
}

func TestContainerProgramsListTheImagePrograms(t *testing.T) {
	want := []string{"/usr/bin/podman", "/usr/bin/docker",
		"/usr/libexec/docker/cli-plugins/docker-compose", "/usr/bin/newuidmap", "/usr/bin/newgidmap"}
	for _, w := range want {
		found := false
		for _, p := range ContainerPrograms {
			found = found || p == w
		}
		if !found {
			t.Fatalf("%s is not locked", w)
		}
	}
}

const (
	testSubuid = "ubuntu:100000:65536\nagent:165536:65536\n1000:231072:65536\nother:296608:65536\n"
	keptSubuid = "ubuntu:100000:65536\nother:296608:65536\n"
)

// Security negative test : with containers off the agent's
// subordinate ids are gone and newuidmap and newgidmap are root-only, so a
// downloaded static podman or crun cannot map a range. Other lines stay.
func TestContainersOffRemovesSubordinateIDsAndLocksIDMaps(t *testing.T) {
	maps := []string{"/usr/bin/newuidmap", "/usr/bin/newgidmap"}
	fsys := newFakeContainerFS(maps...)
	for _, p := range maps {
		fsys.files[p].mode = 0o4755 // setuid, as the image has them
	}
	fsys.data["/etc/subuid"] = []byte(testSubuid)
	fsys.data["/etc/subgid"] = []byte(testSubuid)
	used := &usedManager{}
	e := newEnv(t, func(c *Config) {
		c.ContainerFS = fsys
		c.ContainerPrograms = maps
		c.SubordinateIDFiles = []string{"/etc/subuid", "/etc/subgid"}
		c.UserManager = used.ensure
	})
	m := testConfigure(e.home)
	m.MountPath, m.WorkingFolder, m.ContainersOff = e.root, e.root, true
	m.GuestUser.Name, m.GuestUser.UID = "agent", 1000
	if err := e.r.Configure(m); err != nil {
		t.Fatal(err)
	}
	for _, p := range maps {
		if f := fsys.files[p]; f.uid != 0 || f.mode != 0o700 {
			t.Fatalf("%s is %d %o, want root 700", p, f.uid, f.mode)
		}
	}
	for _, f := range []string{"/etc/subuid", "/etc/subgid"} {
		if got := string(fsys.data[f]); got != keptSubuid {
			t.Fatalf("%s is %q, want %q", f, got, keptSubuid)
		}
	}
}

// With containers on, the id files are not touched.
func TestContainersOnKeepsSubordinateIDs(t *testing.T) {
	fsys := newFakeContainerFS()
	fsys.data["/etc/subuid"] = []byte(testSubuid)
	containersRun(t, false, fsys, nil)
	if got := string(fsys.data["/etc/subuid"]); got != testSubuid || len(fsys.changes()) != 0 {
		t.Fatalf("subuid %q, changes %v", got, fsys.changes())
	}
}

// A file without the user's lines, or missing, is left alone; a failed
// rewrite fails the lock.
func TestDropSubordinateIDsEdges(t *testing.T) {
	fsys := newFakeContainerFS()
	fsys.data["/etc/subuid"] = []byte(keptSubuid)
	if err := LockContainers(fsys, nil, []string{"/etc/subuid", "/etc/absent"}, "agent", 1000); err != nil {
		t.Fatal(err)
	}
	if len(fsys.changes()) != 0 {
		t.Fatalf("changes %v", fsys.changes())
	}
	fsys.data["/etc/subuid"] = []byte(testSubuid)
	fsys.failWrite = true
	if err := LockContainers(fsys, nil, []string{"/etc/subuid"}, "agent", 1000); err == nil {
		t.Fatal("lock worked although the rewrite failed")
	}
}
