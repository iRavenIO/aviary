package live

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

// pair is a folder on a Mac, one in a run, and the two sides between them.
type pair struct {
	t               *testing.T
	mac, box, state string
	sync            *Sync
	w               net.Conn
	first           bool
	served          chan error
}

func newPair(t *testing.T, exclude ...string) *pair {
	t.Helper()
	dir := t.TempDir()
	p := &pair{t: t, mac: dir + "/mac", box: dir + "/box", state: dir + "/state"}
	for _, d := range []string{p.mac, p.box} {
		if err := os.Mkdir(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	p.sync = &Sync{Dir: p.mac, State: p.state, Exclude: exclude, Pause: time.Millisecond}
	p.open()
	return p
}

func (p *pair) open() {
	p.t.Helper()
	if err := p.sync.Open(p.t.Context()); err != nil {
		p.t.Fatal(err)
	}
	p.t.Cleanup(func() { _ = p.sync.Close() })
	p.connect(PhaseRun)
}

func (p *pair) connect(phase string) {
	a, b := net.Pipe()
	served := make(chan error, 1)
	p.w, p.first, p.served = a, true, served
	go func() { served <- Box{Dir: p.box, Phase: phase}.Serve(p.t.Context(), b) }()
	p.sync.box = map[string]Entry{}
	p.t.Cleanup(func() { _ = a.Close() })
}

// rounds makes looks until nothing is left to do.
func (p *pair) rounds() {
	p.t.Helper()
	w := newWire(p.w)
	for range 60 {
		r, err := p.sync.round(p.t.Context(), w, p.first)
		if err != nil {
			p.t.Fatal(err)
		}
		p.first = false
		if r.steps == 0 && !r.busy {
			return
		}
		if r.busy {
			time.Sleep(100 * time.Millisecond)
		}
	}
	p.t.Fatalf("no end: %+v", p.sync.status)
}

func put(t *testing.T, root, name, text string) {
	t.Helper()
	full := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-time.Minute) // so that it is not "written just now"
	if err := os.Chtimes(full, old, old); err != nil {
		t.Fatal(err)
	}
}

func remove(t *testing.T, root, name string) {
	t.Helper()
	if err := os.RemoveAll(filepath.Join(root, name)); err != nil {
		t.Fatal(err)
	}
}

// has compares a file. "-" stands for none.
func has(t *testing.T, root, name, text string) {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(root, name))
	if text == "-" {
		if err == nil {
			t.Errorf("%s/%s is there: %q", filepath.Base(root), name, b)
		}
		return
	}
	if err != nil || string(b) != text {
		t.Errorf("%s/%s: %q %v, want %q", filepath.Base(root), name, b, err, text)
	}
}

func TestBothSidesGetWhatTheOtherOneChanged(t *testing.T) {
	p := newPair(t, "node_modules")
	put(t, p.mac, "a.txt", "a")
	put(t, p.mac, "sub/b.txt", "b")
	put(t, p.mac, "empty/.keep", "")
	put(t, p.mac, ".env", "SECRET=1")
	put(t, p.mac, "node_modules/x/i.js", "mac")
	put(t, p.mac, "web/.npmrc", "//r/:_authToken=abc")
	if err := os.Symlink("sub/b.txt", p.mac+"/link"); err != nil {
		t.Fatal(err)
	}
	p.rounds()
	has(t, p.box, "a.txt", "a")
	has(t, p.box, "link", "b")
	has(t, p.box, ".env", "-")
	has(t, p.box, "node_modules/x/i.js", "-")
	has(t, p.box, "web/.npmrc", "-")

	put(t, p.box, "a.txt", "a2")
	put(t, p.box, "new/deep/c.txt", "c")
	put(t, p.box, ".env", "FROM=box")
	put(t, p.mac, "sub/b.txt", "b2")
	remove(t, p.mac, "empty")
	if err := os.Chmod(p.box+"/new/deep/c.txt", 0o755); err != nil {
		t.Fatal(err)
	}
	p.rounds()
	has(t, p.mac, "a.txt", "a2")
	has(t, p.mac, "new/deep/c.txt", "c")
	has(t, p.mac, ".env", "SECRET=1")
	has(t, p.box, "sub/b.txt", "b2")
	if _, err := os.Stat(p.box + "/empty"); err == nil {
		t.Error("the folder is still there")
	}
	if info, err := os.Stat(p.mac + "/new/deep/c.txt"); err != nil || info.Mode().Perm() != 0o755 {
		t.Error(info, err)
	}
	remove(t, p.box, "new")
	remove(t, p.box, "link")
	p.rounds()
	has(t, p.mac, "new/deep/c.txt", "-")
	if _, err := os.Lstat(p.mac + "/new"); err == nil {
		t.Error("the folder is still there")
	}
	if s := p.sync.status; s.Waiting() || len(s.Left) != 1 || s.Left["web/.npmrc"] == "" {
		t.Errorf("%+v", s)
	}
	for _, root := range []string{p.mac, p.box} {
		_ = filepath.WalkDir(root, func(name string, _ os.DirEntry, _ error) error {
			if strings.Contains(name, hidden) {
				t.Error("left behind:", name)
			}
			return nil
		})
	}
}

func TestAConflictWaitsAndLosesNothing(t *testing.T) {
	for _, take := range []string{TakeMac, TakeRun} {
		p := newPair(t)
		put(t, p.mac, "a", "0")
		put(t, p.mac, "gone", "0")
		p.rounds()
		put(t, p.mac, "a", "mac")
		put(t, p.box, "a", "box")
		remove(t, p.mac, "gone")
		put(t, p.box, "gone", "changed")
		p.rounds()
		has(t, p.mac, "a", "mac")
		has(t, p.box, "a", "box")
		has(t, p.state, "from-the-run/a", "box")
		has(t, p.mac, "gone", "changed") // what somebody wrote wins over a deletion
		if c := p.sync.status.Conflicts; !slices.Equal(c, []string{"a"}) {
			t.Fatal(c)
		}
		if err := Choose(p.state, take, []string{"a"}); err != nil {
			t.Fatal(err)
		}
		p.rounds()
		has(t, p.mac, "a", map[string]string{TakeMac: "mac", TakeRun: "box"}[take])
		has(t, p.box, "a", map[string]string{TakeMac: "mac", TakeRun: "box"}[take])
		if p.sync.status.Waiting() {
			t.Errorf("%+v", p.sync.status)
		}
	}
}

// What an editor or a shell of the Mac would run comes from the run only when the person takes it.
func TestWhatStartsAProgramOnTheMacWaits(t *testing.T) {
	p := newPair(t)
	put(t, p.mac, ".vscode/tasks.json", "mine")
	put(t, p.mac, ".husky/pre-commit", "mine")
	p.rounds()
	has(t, p.box, ".vscode/tasks.json", "mine") // the run gets what the person has
	put(t, p.box, ".vscode/tasks.json", "theirs")
	put(t, p.box, "web/.Envrc", "theirs")
	remove(t, p.box, ".husky/pre-commit")
	put(t, p.box, "a.txt", "a")
	p.rounds()
	has(t, p.mac, ".vscode/tasks.json", "mine")
	has(t, p.mac, "web/.Envrc", "-")
	has(t, p.mac, ".husky/pre-commit", "mine")
	has(t, p.mac, "a.txt", "a")
	want := []string{".husky/pre-commit", ".vscode/tasks.json", "web/.Envrc"}
	if c := p.sync.status.Conflicts; !slices.Equal(c, want) {
		t.Fatal(c)
	}
	if err := Choose(p.state, TakeRun, []string{".vscode/tasks.json"}); err != nil {
		t.Fatal(err)
	}
	if err := Choose(p.state, TakeMac, want[:1]); err != nil {
		t.Fatal(err)
	}
	p.rounds()
	has(t, p.mac, ".vscode/tasks.json", "theirs")
	has(t, p.box, ".husky/pre-commit", "mine")
	put(t, p.box, ".vscode/tasks.json", "another")
	p.rounds()
	has(t, p.mac, ".vscode/tasks.json", "theirs") // a later version waits again
	want[0] = ".vscode/tasks.json"
	want = slices.Delete(want, 1, 2)
	if c := p.sync.status.Conflicts; !slices.Equal(c, want) {
		t.Error(c)
	}
}

func TestManyDeletionsWait(t *testing.T) {
	for _, take := range []string{TakeMac, TakeRun} {
		p := newPair(t)
		for i := range 20 {
			put(t, p.mac, fmt.Sprintf("d/%d", i), "x")
		}
		p.rounds()
		remove(t, p.box, "d")
		p.rounds()
		has(t, p.mac, "d/3", "x")
		if n := len(p.sync.status.RunDeletes); n != 20 {
			t.Fatal(n)
		}
		if err := Choose(p.state, take, nil); err != nil {
			t.Fatal(err)
		}
		p.rounds()
		want := map[string]string{TakeMac: "x", TakeRun: "-"}[take]
		has(t, p.mac, "d/3", want)
		has(t, p.box, "d/3", want)
	}
}

func TestWhatTheRunCannotDo(t *testing.T) {
	p := newPair(t)
	outside := filepath.Dir(p.mac) + "/outside"
	put(t, outside, "file", "mine")
	put(t, p.mac, "a", "a")
	p.rounds()
	for name, target := range map[string]string{"abs": outside, "up": "../outside", "round": "x/../../outside", "git": ".git/hooks"} {
		if err := os.Symlink(target, filepath.Join(p.box, name)); err != nil {
			t.Fatal(err)
		}
	}
	p.rounds()
	for _, name := range []string{"abs", "up", "round", "git"} {
		if _, err := os.Lstat(filepath.Join(p.mac, name)); err == nil {
			t.Error("taken:", name)
		}
		if p.sync.status.Left[name] == "" {
			t.Error("nobody is told of", name)
		}
	}
	// A folder that became a link on the Mac is not followed.
	put(t, p.mac, "f/x", "x")
	p.rounds()
	tree := p.sync.mac
	remove(t, p.mac, "f")
	if err := os.Symlink(outside, p.mac+"/f"); err != nil {
		t.Fatal(err)
	}
	e := Entry{Path: "f/file", Kind: File, Mode: 0o644, Size: 1, Sum: sumText("y")}
	if err := tree.Put(e, nil, strings.NewReader("y")); err == nil {
		t.Error("a link was followed")
	}
	if err := tree.Delete(Entry{Path: "f/file", Kind: File, Sum: sumText("mine"), Mode: 0o644}); err == nil {
		t.Error("a link was followed")
	}
	has(t, outside, "file", "mine")
	for _, name := range []string{"", ".", "..", "/a", "a/", "a//b", "a/../b", ".git/config", "x/.GIT/hooks/a", ".g\u200cit", "a\x00", hidden + "x"} {
		if checkPath(name) == nil {
			t.Errorf("the path %q is taken", name)
		}
	}
}

func sumText(text string) string {
	dir, _ := os.MkdirTemp("", "")
	defer func() { _ = os.RemoveAll(dir) }()
	_ = os.WriteFile(dir+"/x", []byte(text), 0o600)
	root, _ := os.OpenRoot(dir)
	defer func() { _ = root.Close() }()
	sum, _, _ := sumOf(root, "x")
	return sum
}

// A write that comes between the look and the exchange is never lost.
func TestAPutFindsAnotherFile(t *testing.T) {
	p := newPair(t)
	put(t, p.mac, "a", "one")
	tree := p.sync.mac
	was := Entry{Path: "a", Kind: File, Mode: 0o644, Size: 3, Sum: sumText("old")}
	e := Entry{Path: "a", Kind: File, Mode: 0o644, Size: 3, Sum: sumText("new")}
	for _, w := range []*Entry{&was, nil} {
		if err := tree.Put(e, w, strings.NewReader("new")); codeOf(err) != Changed {
			t.Error(err)
		}
		has(t, p.mac, "a", "one")
	}
	if err := tree.Delete(was); codeOf(err) != Changed {
		t.Error(err)
	}
	has(t, p.mac, "a", "one")
	good := Entry{Path: "a", Kind: File, Mode: 0o644, Size: 3, Sum: sumText("one")}
	if err := tree.Put(e, &good, strings.NewReader("nex")); codeOf(err) != Changed {
		t.Error(err)
	}
	has(t, p.mac, "a", "one")
	if err := tree.Put(e, &good, strings.NewReader("new")); err != nil {
		t.Error(err)
	}
	has(t, p.mac, "a", "new")
	if names, _ := os.ReadDir(p.mac); len(names) != 1 {
		t.Error(names)
	}
}

func TestTwoNamesThatAreOneOnTheMac(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("it needs a disk of a Mac")
	}
	p := newPair(t)
	put(t, p.mac, "Readme", "mac")
	put(t, p.mac, "Dir/a", "mac")
	p.rounds()
	// On this disk the run cannot have both names, so the Mac gets the second one alone.
	for _, e := range []Entry{{Path: "README", Kind: File, Mode: 0o644, Size: 3, Sum: sumText("box")}, {Path: "dir", Kind: Folder}} {
		if err := p.sync.mac.Put(e, nil, strings.NewReader("box")); codeOf(err) != Changed {
			t.Error(err)
		}
		if !p.sync.mac.clash(e.Path) {
			t.Error("no clash:", e.Path)
		}
	}
	has(t, p.mac, "Readme", "mac")
	// A new name for the same file goes over.
	if err := os.Rename(p.box+"/Readme", p.box+"/README"); err != nil {
		t.Fatal(err)
	}
	p.rounds()
	if names, _ := namesIn(p.sync.mac.root); !slices.Contains(names, "README") {
		t.Error(names)
	}
}

func TestTheLineBreaksAndComesBack(t *testing.T) {
	p := newPair(t)
	put(t, p.mac, "a", "a")
	put(t, p.mac, "b", "b")
	p.rounds()
	_ = p.w.Close()
	<-p.served
	if err := p.sync.Close(); err != nil {
		t.Fatal(err)
	}
	put(t, p.mac, "a", "a2")
	put(t, p.box, "b", "b2")
	remove(t, p.box, "a")
	p.open()
	p.rounds()
	has(t, p.box, "a", "a2")
	has(t, p.mac, "b", "b2")
	remove(t, p.box, "b")
	p.rounds()
	has(t, p.mac, "b", "-")
}

func TestOneLiveCopyForAFolder(t *testing.T) {
	p := newPair(t)
	for _, other := range []*Sync{{Dir: p.mac, State: t.TempDir()}, {Dir: p.box, State: p.state}} {
		if err := other.Open(t.Context()); !errors.Is(err, ErrBusy) {
			t.Error(err)
		}
	}
	inside := &Sync{Dir: p.box, State: p.box + "/state"}
	if err := inside.Open(t.Context()); err == nil {
		t.Error("the state is inside the folder")
	}
	if err := p.sync.Close(); err != nil {
		t.Error(err)
	}
	after := &Sync{Dir: p.mac, State: p.state}
	if err := errors.Join(after.Open(t.Context()), after.Close()); err != nil {
		t.Error(err)
	}
}

func TestLocalNamesAreTheBuiltInOnes(t *testing.T) {
	b, err := os.ReadFile("../../../shared/defaults/defaults.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Tree struct {
			Run struct {
				Filesystem struct {
					VMLocal []string `json:"vmLocal"`
				} `json:"filesystem"`
			} `json:"run"`
		} `json:"tree"`
	}
	if err := json.Unmarshal(b, &file); err != nil || !slices.Equal(file.Tree.Run.Filesystem.VMLocal, Local) {
		t.Error(file, err)
	}
}

func TestUndo(t *testing.T) {
	p := newPair(t)
	put(t, p.mac, "a", "a")
	put(t, p.mac, "b", "b")
	put(t, p.mac, "c", "c")
	p.rounds()
	put(t, p.box, "a", "run")
	put(t, p.box, "c", "run")
	put(t, p.box, "made/x", "run")
	remove(t, p.box, "b")
	p.rounds()
	has(t, p.mac, "made/x", "run")
	put(t, p.mac, "a", "person")
	p.rounds()
	put(t, p.box, "a", "run again")
	p.rounds()
	put(t, p.mac, "c", "the person wrote after the run")
	stays, err := p.sync.Undo(t.Context())
	if err != nil || !slices.Equal(stays, []string{"c"}) {
		t.Error(stays, err)
	}
	has(t, p.mac, "a", "person")
	has(t, p.mac, "b", "b")
	has(t, p.mac, "made/x", "-")
	if _, err := os.Stat(p.mac + "/made"); err == nil {
		t.Error("the folder stays")
	}
}

func inGit(t *testing.T, dir string, args ...string) string {
	t.Helper()
	c := exec.CommandContext(t.Context(), "/usr/bin/git", append([]string{"-C", dir, "-c", "user.name=a", "-c", "user.email=a@example.com"}, args...)...)
	c.Env = []string{"HOME=" + t.TempDir(), "GIT_CONFIG_NOSYSTEM=1", "PATH=/usr/bin:/bin"}
	out, err := c.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v %s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func TestGitGoesOverAsAWhole(t *testing.T) {
	p := newPair(t)
	inGit(t, p.mac, "init", "--quiet", "-b", "main")
	put(t, p.mac, "a", "a")
	inGit(t, p.mac, "add", "a")
	inGit(t, p.mac, "commit", "--quiet", "-m", "one")
	inGit(t, p.mac, "remote", "add", "origin", "https://me:secret@example.com/r.git")
	inGit(t, p.mac, "config", "core.fsmonitor", "/bin/mine")
	inGit(t, p.mac, "config", "--unset", "core.fsmonitor")
	put(t, p.mac, ".git/hooks/pre-commit", "mine")
	p.rounds()
	if out := inGit(t, p.box, "status", "--porcelain"); out != "" {
		t.Error(out)
	}
	if got, want := inGit(t, p.box, "rev-parse", "HEAD"), inGit(t, p.mac, "rev-parse", "HEAD"); got != want {
		t.Error(got, want)
	}
	if u := inGit(t, p.box, "remote", "get-url", "origin"); u != "https://example.com/r.git" {
		t.Error(u)
	}
	has(t, p.box, ".git/hooks/pre-commit", "-")
	config, err := os.ReadFile(p.mac + "/.git/config")
	if err != nil {
		t.Fatal(err)
	}
	// Somebody only asks for the state on both sides. That is no change.
	gave, took := p.sync.status.Gave, p.sync.status.Took
	inGit(t, p.mac, "status")
	inGit(t, p.box, "status")
	p.rounds()
	if s := p.sync.status; s.Gave != gave || s.Took != took {
		t.Errorf("%+v", s)
	}
	put(t, p.box, "a", "a2")
	put(t, p.box, ".git/hooks/post-checkout", "evil")
	inGit(t, p.box, "config", "core.sshCommand", "evil")
	inGit(t, p.box, "commit", "--quiet", "-am", "two")
	p.rounds()
	if got, want := inGit(t, p.mac, "rev-parse", "HEAD"), inGit(t, p.box, "rev-parse", "HEAD"); got != want {
		t.Error(got, want)
	}
	if out := inGit(t, p.mac, "status", "--porcelain"); out != "" {
		t.Error(out)
	}
	inGit(t, p.mac, "fsck", "--full")
	has(t, p.mac, ".git/config", string(config))
	has(t, p.mac, ".git/hooks/pre-commit", "mine")
	has(t, p.mac, ".git/hooks/post-checkout", "-")

	// The run deletes it. That always waits for a yes.
	remove(t, p.box, ".git")
	p.rounds()
	if w := p.sync.status.RunDeletes; !slices.Equal(w, []string{".git"}) {
		t.Error(w)
	}
	if err := Choose(p.state, TakeMac, nil); err != nil {
		t.Fatal(err)
	}
	p.rounds()
	inGit(t, p.box, "fsck", "--full")

	// Both commit: a conflict, and the version of the run is beside.
	for _, dir := range []string{p.mac, p.box} {
		inGit(t, dir, "commit", "--quiet", "--allow-empty", "-m", filepath.Base(dir))
	}
	p.rounds()
	if c := p.sync.status.Conflicts; !slices.Equal(c, []string{".git"}) {
		t.Fatalf("%+v", p.sync.status)
	}
	if got := inGit(t, p.state+"/from-the-run", "log", "-1", "--format=%s"); got != "box" {
		t.Error(got)
	}
	if err := Choose(p.state, TakeRun, nil); err != nil {
		t.Fatal(err)
	}
	p.rounds()
	if got := inGit(t, p.mac, "log", "-1", "--format=%s"); got != "box" {
		t.Error(got)
	}
	if stays, err := p.sync.Undo(t.Context()); err != nil || len(stays) != 0 {
		t.Error(stays, err)
	}
	if got := inGit(t, p.mac, "log", "-1", "--format=%s"); got != "mac" {
		t.Error(got)
	}
	has(t, p.mac, ".git/hooks/pre-commit", "mine")
}

func TestAWorkingGitWaits(t *testing.T) {
	p := newPair(t)
	inGit(t, p.mac, "init", "--quiet", "-b", "main")
	p.rounds()
	inGit(t, p.box, "commit", "--quiet", "--allow-empty", "-m", "one")
	put(t, p.box, ".git/index.lock", "")
	w := newWire(p.w)
	for range 3 {
		r, err := p.sync.round(t.Context(), w, false)
		if err != nil || !r.busy || r.steps != 0 {
			t.Fatal(r, err)
		}
	}
	remove(t, p.box, ".git/index.lock")
	p.rounds()
	if got := inGit(t, p.mac, "log", "-1", "--format=%s"); got != "one" {
		t.Error(got)
	}
}

func TestSharedConfig(t *testing.T) {
	const text = `[core]
	repositoryformatversion = 0
	sshCommand = evil
	pager = evil
[credential]
	helper = store
[remote "origin"]
	url = ssh://git:pw@example.com/a
	fetch = +refs/heads/*:refs/remotes/origin/*
	receivepack = evil
[remote "disk"]
	url = ext::sh -c evil
[remote "user"]
	url = git@example.com:a/b.git
[include]
	path = ~/x
[branch "main"]
	remote = origin
	merge = a\
	b
[filter "x"]
	clean = evil
`
	const want = `[core]
	repositoryformatversion = 0
[remote "origin"]
	url = ssh://git@example.com/a
	fetch = +refs/heads/*:refs/remotes/origin/*
[remote "user"]
	url = git@example.com:a/b.git
[branch "main"]
	remote = origin
`
	if got := shareable(text); got != want {
		t.Errorf("%s", got)
	}
}

func TestThePhasesOfARun(t *testing.T) {
	p := newPair(t)
	_ = p.w.Close()
	put(t, p.mac, "a", "a")
	p.connect(PhaseFirst)
	if phase, err := p.sync.Run(t.Context(), p.w); phase != PhaseFirst || err != nil || <-p.served != nil {
		t.Fatal(phase, err)
	}
	has(t, p.box, "a", "a")
	p.connect(PhaseRun)
	done := make(chan error, 1)
	go func() {
		phase, err := p.sync.Run(t.Context(), p.w)
		if phase != "" {
			t.Error(phase)
		}
		done <- err
	}()
	put(t, p.box, "b", "b")
	for end := time.Now().Add(20 * time.Second); ; time.Sleep(time.Millisecond) {
		if _, err := os.Stat(p.mac + "/b"); err == nil {
			break
		}
		if time.Now().After(end) {
			t.Fatal("it never came")
		}
	}
	_ = p.w.Close()
	if err := <-done; err == nil {
		t.Error("the end of the stream was no error")
	}
	// Written at the very end, so that the first look finds it still written.
	if err := os.WriteFile(p.box+"/last", []byte("last"), 0o644); err != nil {
		t.Fatal(err)
	}
	p.connect(PhaseLast)
	if phase, err := p.sync.Run(t.Context(), p.w); phase != PhaseLast || err != nil || <-p.served != nil {
		t.Fatal(phase, err)
	}
	has(t, p.mac, "last", "last")
	if s, err := ReadStatus(p.state); err != nil || !s.Done {
		t.Errorf("%+v %v", s, err)
	}
}

// liar answers a question of the Mac with what it likes.
func liar(t *testing.T, answers ...any) error {
	t.Helper()
	p := newPair(t)
	put(t, p.mac, "a", "a")
	a, b := net.Pipe()
	go func() { _, _ = io.Copy(io.Discard, b) }()
	go func() {
		w := newWire(b)
		for _, m := range answers {
			if raw, is := m.([]byte); is {
				_, _ = w.w.Write(raw)
			} else {
				_ = w.say(m)
			}
		}
		_ = w.w.Flush()
		_ = b.Close()
	}()
	p.sync.box = map[string]Entry{}
	w := newWire(a)
	var err error
	for err == nil {
		_, err = p.sync.round(t.Context(), w, false)
	}
	has(t, p.mac, "a", "a")
	if names, _ := os.ReadDir(p.mac); len(names) != 1 {
		t.Error(names)
	}
	if _, lost := os.Stat(filepath.Dir(p.mac) + "/evil"); lost == nil {
		t.Error("written outside")
	}
	return err
}

func TestAHostileRun(t *testing.T) {
	evil := Entry{Path: "x", Kind: File, Mode: 0o644, Size: 4, Sum: sumText("evil")}
	gitDir := Entry{Path: ".git", Kind: Git, Sum: sumText("evil")}
	piece := []byte{0, 0, 0, 4, 'e', 'v', 'i', 'l', 0, 0, 0, 4, 'e', 'v', 'i', 'l', 0, 0, 0, 0}
	for name, all := range map[string][]any{
		"a path that leads out":   {answer{Entries: []Entry{{Path: "../evil", Kind: Folder}}}},
		"a file in .git":          {answer{Entries: []Entry{{Path: ".git/config", Kind: File, Sum: evil.Sum}}}},
		"a .git that is a file":   {answer{Entries: []Entry{{Path: ".git", Kind: File, Sum: evil.Sum}}}},
		"rights that are none":    {answer{Entries: []Entry{{Path: "x", Kind: File, Mode: 0o4755, Sum: evil.Sum}}}},
		"a content that is long":  {answer{Entries: []Entry{evil}}, answer{}, answer{}, piece},
		"a hook in a list":        {answer{Entries: []Entry{gitDir}}, answer{}, answer{Members: []Member{{Path: "HOOKS/post-checkout", Mode: 0o755, Size: 4, Sum: evil.Sum}}}},
		"a list in another order": {answer{Entries: []Entry{gitDir}}, answer{}, answer{Members: []Member{{Path: "b", Sum: evil.Sum}, {Path: "a", Sum: evil.Sum}}}},
		"a message that is long":  {[]byte{0xff, 0, 0, 0}},
		"no message":              {[]byte{0, 0, 0, 2, 'x', 'x'}},
	} {
		if err := liar(t, all...); err == nil {
			t.Error(name)
		}
	}
}

func TestPiecesBreakOff(t *testing.T) {
	var b bytes.Buffer
	w := newWire(&b)
	_ = w.send(io.MultiReader(strings.NewReader("abc"), nothing{}))
	_ = w.say(answer{Text: "next"})
	_ = w.w.Flush()
	p := &pieces{w: w, room: 10}
	if _, err := io.ReadAll(p); codeOf(err) != Changed {
		t.Error(err)
	}
	if err := p.Close(); err != nil {
		t.Error(err)
	}
	var a answer
	if err := w.hear(&a); err != nil || a.Text != "next" {
		t.Error(a, err)
	}
	var r *Refused
	if errors.As(context.Canceled, &r) {
		t.Error("no")
	}
}
