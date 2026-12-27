package agent

import (
	"context"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/clean"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
)

// sessionPath is the project path of the session tests, in the fixture root.
const sessionPath = "/Users/someone/project"

// sessionFS is the fake kernel of an image session: folders are made in the
// fixture's root, mounts do nothing. With keep set, the mount point is not
// removed, as if the unmount had left the path in the image.
type sessionFS struct {
	root string
	keep bool
}

func (h sessionFS) real(p string) string { return filepath.Join(h.root, filepath.FromSlash(p)) }

func (sessionFS) Mount(string, string, string, run.MountFlags) error { return nil }
func (sessionFS) Bind(string, string) error                          { return nil }
func (h sessionFS) MkdirAll(p string, mode fs.FileMode) error        { return os.MkdirAll(h.real(p), mode) }
func (sessionFS) MkdirOwned(string, fs.FileMode, int, int) error     { return nil }
func (sessionFS) ReadDir(string) ([]fs.DirEntry, error)              { return nil, nil }
func (h sessionFS) IsDir(p string) (bool, error) {
	st, err := os.Lstat(h.real(p))
	if err != nil {
		return false, nil
	}
	return st.IsDir(), nil
}
func (sessionFS) MakeMountPoint(string) error       { return nil }
func (sessionFS) BindReadOnly(string, string) error { return nil }
func (sessionFS) Unmount(string) error              { return nil }
func (h sessionFS) RemoveFolder(p string) error {
	if h.keep {
		return nil
	}
	return os.Remove(h.real(p))
}

func withSession(keep bool) func(*Config) {
	return func(c *Config) {
		c.Run = run.New(run.Config{
			GitHTTPS:    func(bool) error { return nil },
			Host:        sessionFS{root: c.Root, keep: keep},
			Spawner:     plainSpawner{},
			Flush:       noFlush{},
			UserManager: noUserManager,
			Log:         func(string, ...any) {},
		})
	}
}

func sessionConfigure() proto.ConfigureSession {
	return proto.ConfigureSession{MountPath: sessionPath, IdleSeconds: 7200}
}

// startSession serves a session VM and configures it.
func startSession(t *testing.T, edit ...func(*Config)) (*fixture, *host) {
	t.Helper()
	f := newFixture(t, func(c *Config) {
		withSession(false)(c)
		for _, e := range edit {
			e(c)
		}
	})
	h := f.connect(true)
	h.hello()
	h.send(sessionConfigure())
	if m, ok := h.next().(proto.Ready); !ok {
		t.Fatalf("configureSession: got %#v", m)
	}
	return f, h
}

func (h *host) sessionCleaned() proto.SessionCleaned {
	h.t.Helper()
	m := h.next()
	s, ok := m.(proto.SessionCleaned)
	if !ok {
		h.t.Fatalf("got %#v, want sessionCleaned", m)
	}
	return s
}

func TestSessionCleanImageUnmountsAndAnswersFindings(t *testing.T) {
	f, h := startSession(t)
	if _, err := os.Stat(filepath.Join(f.root, sessionPath)); err != nil {
		t.Fatalf("no mount point: %v", err)
	}
	writeFile(t, filepath.Join(f.root, "root/.npmrc"), "//registry/:_authToken=x", 0)
	h.send(proto.CleanImage{ProjectPath: sessionPath})
	got := h.sessionCleaned()
	if !slices.Equal(got.FoundFiles, []string{"/root/.npmrc"}) || got.PrivilegeFault != "" {
		t.Fatalf("got %+v", got)
	}
	// The mount point and the folders made for it are gone; Clean ran.
	for _, p := range []string{sessionPath, "/Users", "/tmp/build-left-this"} {
		if _, err := os.Lstat(filepath.Join(f.root, p)); !os.IsNotExist(err) {
			t.Fatalf("%s left: %v", p, err)
		}
	}
	// The seal goes on with the manifest.
	h.send(proto.CollectManifest{})
	if m, ok := h.next().(proto.Manifest); !ok {
		t.Fatalf("collectManifest: got %#v", m)
	}
}

// Negative: sudo for the agent user, left by the root shell, is reported.
func TestSessionCleanImageReportsAPrivilegeFault(t *testing.T) {
	f, h := startSession(t)
	writeFile(t, filepath.Join(f.root, "etc/group"), "sudo:x:27:agent\n", 0o644)
	h.send(proto.CleanImage{ProjectPath: sessionPath})
	if got := h.sessionCleaned(); got.PrivilegeFault != "agent is in the group sudo" {
		t.Fatalf("got %+v", got)
	}
}

// Negative: when the project path is still in the image after the unmount,
// cleanImage fails.
func TestSessionCleanImageFailsWhenTheMountPathIsLeft(t *testing.T) {
	_, h := startSession(t, withSession(true))
	h.send(proto.CleanImage{ProjectPath: sessionPath})
	h.status(StateCleanFailed)
}

// Negative: cleanImage must name the session's own mount path, so Clean
// checks the path that held the copy.
func TestSessionCleanImageRefusesAnotherPath(t *testing.T) {
	for _, p := range []string{"", "/Users/someone", "/Users/someone/other"} {
		f, h := startSession(t)
		h.send(proto.CleanImage{ProjectPath: p})
		h.status(StateCleanFailed)
		if _, err := os.Stat(filepath.Join(f.root, sessionPath)); err != nil {
			t.Fatalf("%q: the copy was unmounted: %v", p, err)
		}
	}
}

// Negative: a found path the protocol cannot carry fails cleanImage instead
// of sending a shorter list.
func TestSessionCleanImageFailsOnAPathTooLong(t *testing.T) {
	_, h := startSession(t, func(c *Config) {
		c.SessionCheck = func(context.Context) (clean.SessionFindings, error) {
			return clean.SessionFindings{FoundFiles: []string{"/" + strings.Repeat("a", proto.SessionFoundFileBytes)}}, nil
		}
	})
	h.send(proto.CleanImage{ProjectPath: sessionPath})
	h.status(StateCleanFailed)
}

func TestSessionAnswerCaps(t *testing.T) {
	files := make([]string, proto.SessionFoundFiles+1)
	for i := range files {
		files[i] = "/root/" + strings.Repeat("x", i+1)
	}
	got := sessionAnswer(clean.SessionFindings{FoundFiles: files, PrivilegeFault: strings.Repeat("é", proto.PrivilegeFaultBytes)})
	if len(got.FoundFiles) != proto.SessionFoundFiles || len(got.PrivilegeFault) > proto.PrivilegeFaultBytes || got.PrivilegeFault == "" {
		t.Fatalf("%d files, fault of %d bytes", len(got.FoundFiles), len(got.PrivilegeFault))
	}
	if err := got.Validate(); err != nil {
		t.Fatal(err)
	}
	exact := sessionAnswer(clean.SessionFindings{FoundFiles: files[:proto.SessionFoundFiles]})
	if len(exact.FoundFiles) != proto.SessionFoundFiles {
		t.Fatalf("%d files", len(exact.FoundFiles))
	}
}

// Negative: a session VM refuses the run and build messages, and the agent's
// channels.
func TestSessionRefusesRunAndBuildMessages(t *testing.T) {
	_, h := startSession(t)
	for _, m := range []proto.HostControl{
		runMessage(t, "/bin/true"),
		sessionConfigure(),
		proto.ConfigureBuild{BuildID: "b1", Environment: map[string]string{}},
		proto.ProvisionStep{Index: 0, Name: "s", Script: "true", TimeoutMs: 1000},
		pipeStart(),
	} {
		h.send(m)
		h.status(StateRefused)
	}
}

// Negative: a run VM refuses configureSession and cleanImage.
func TestRunVMRefusesSessionMessages(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(runMessage(t, "/bin/sh", "-c", "sleep 30"))
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	h.send(sessionConfigure())
	h.status(StateRefused)
	h.send(proto.CleanImage{ProjectPath: sessionPath})
	h.status(StateRefused)
}

// Negative: a build VM refuses configureSession, and its cleanImage stays a
// build's (a status, no session check).
func TestBuildVMRefusesConfigureSession(t *testing.T) {
	f := newFixture(t, withRun(nil))
	h := f.connect(true)
	h.hello()
	h.send(proto.ConfigureBuild{BuildID: "b1", Environment: map[string]string{}})
	if _, ok := h.next().(proto.Ready); !ok {
		t.Fatal("no ready")
	}
	h.send(sessionConfigure())
	h.status(StateRefused)
	h.send(proto.CleanImage{ProjectPath: sessionPath})
	h.status(StateCleaned)
}
