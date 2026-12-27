package pod

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

// request opens a files stream, sends m and what follows, and ends this direction.
func (k *keeper) request(id string, m link.Message, more []byte) *link.Stream {
	k.t.Helper()
	s, err := k.link.OpenChannel(within(k.t), link.FilesChannel, id)
	if err != nil {
		k.t.Fatal(err)
	}
	if err := link.WriteMessage(s, m); err != nil {
		k.t.Fatal(err)
	}
	if _, err := s.Write(more); err != nil {
		k.t.Fatal(err)
	}
	_ = s.CloseWrite()
	return s
}

// answer gives the last message, or the code of a Failed.
func (k *keeper) answer(id string, m link.Message, more []byte) (link.Message, string) {
	k.t.Helper()
	s := k.request(id, m, more)
	var last link.Message
	for {
		m, err := link.ReadMessage(s, link.FilesChannel, link.GuestSide)
		if errors.Is(err, io.EOF) {
			return last, ""
		}
		if err != nil {
			k.t.Fatalf("%s: %v", id, err)
		}
		if f, is := m.(link.Failed); is {
			k.t.Logf("%s: %s", id, f.Error)
			return m, f.Code
		}
		last = m
	}
}

func (k *keeper) fetch(id string, m link.Message) map[string]string {
	k.t.Helper()
	got := map[string]string{}
	err := link.ReadFiles(k.request(id, m, nil), link.GuestSide, 0, func(t *link.Tree) error {
		for _, e := range t.Entries {
			got[e.Path] = e.Kind
		}
		return nil
	}, func(e link.Entry, r io.Reader) error {
		b, err := io.ReadAll(r)
		got[e.Path] = string(b)
		return err
	})
	if err != nil {
		k.t.Fatalf("%s: %v", id, err)
	}
	return got
}

func oneFile(t *testing.T, path, content string) []byte {
	t.Helper()
	tree := link.NewTree(0)
	if err := tree.Add(link.Entry{Path: path, Kind: link.FileEntry, Size: int64(len(content))}); err != nil {
		t.Fatal(err)
	}
	var b bytes.Buffer
	if err := link.SendFiles(&b, tree, func(link.Entry) (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader(content)), nil
	}); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func workFolder(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return dir + "/work"
}

func TestFilesOfARun(t *testing.T) {
	work := workFolder(t)
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet()
	refused := func(k *keeper, id string, m link.Message, more []byte) {
		t.Helper()
		if _, code := k.answer(id, m, more); code != link.FailedRefused {
			t.Errorf("%s: %q", id, code)
		}
	}
	refused(k, "early", link.Put{Path: work}, oneFile(t, "a", "one\n"))
	refused(k, "early-get", link.Get{Path: "/etc"}, nil)
	k.configure()
	if m, _ := k.answer("put", link.Put{Path: work}, oneFile(t, "a", "one\n")); m != (link.Done{}) {
		t.Fatalf("put: %+v", m)
	}
	refused(k, "no-base", link.Result{Form: link.PatchForm}, nil)
	if m, _ := k.answer("base", link.Base{Path: work}, nil); m != (link.Done{}) {
		t.Fatalf("base: %+v", m)
	}
	refused(k, "base-again", link.Base{Path: work}, nil)

	k.send(shell(link.MainExec, "cd "+work+"; echo two > a; mkdir .git; echo x > .git/config; exec sleep 100"))
	want[link.Started](k)
	eventually(t, "the program wrote", func() bool { _, err := os.Stat(work + "/.git/config"); return err == nil })
	refused(k, "late-base", link.Base{Path: work}, nil)
	refused(k, "late-clone", link.Clone{Path: work + "/x", URL: "https://git.example/a"}, nil)
	if m, _ := k.answer("live-put", link.Put{Path: work}, oneFile(t, "b", "from outside")); m != (link.Done{}) {
		t.Errorf("a put beside the program: %+v", m)
	}
	if got := k.fetch("live-get", link.Get{Path: work + "/b"}); got["b"] != "from outside" {
		t.Errorf("a get beside the program: %v", got)
	}

	// What is left can be fetched after the stop, and by another keeper.
	k.send(link.Stop{})
	want[link.Exited](k)
	want[link.Stopped](k)
	if got := k.fetch("patch", link.Result{Form: link.PatchForm}); !strings.Contains(got[link.PatchName], "-one\n+two\n") {
		t.Errorf("the patch: %v", got)
	}
	refused(k, "stopped-put", link.Put{Path: work}, oneFile(t, "c", "x"))
	p.newKeeper()
	p.cut(0)
	p.cut(1)
	p.mend()
	k = p.keeper.greet()
	got := k.fetch("changes", link.Result{Form: link.ChangesForm})
	if len(got) != 2 || got["a"] != "two\n" || got["b"] != "from outside" {
		t.Errorf("the changes: %v", got)
	}
	refused(k, "ended-put", link.Put{Path: work}, oneFile(t, "c", "x"))
}

// No program starts while the base is taken: it could change what the base is.
func TestAStartWaitsForTheBase(t *testing.T) {
	work := workFolder(t)
	if err := os.Mkdir(work, 0o755); err != nil {
		t.Fatal(err)
	}
	inside, on := make(chan struct{}), make(chan struct{})
	goOn := sync.OnceFunc(func() { close(on) })
	m := &fakeMachine{}
	k := startPod(t, m, nil).keeper.greet().configure()
	defer goOn()
	m.beforeFiles(func() { close(inside); <-on })
	s := k.request("base", link.Base{Path: work}, nil)
	<-inside
	k.send(shell(link.MainExec, "true"))
	want[link.NotStarted](k)
	goOn()
	if m, err := link.ReadMessage(s, link.FilesChannel, link.GuestSide); m != (link.Done{}) {
		t.Errorf("%+v, %v", m, err)
	}
	k.send(shell("x-1", "true"))
	want[link.Started](k)
}

func TestAPutThatIsGivenUp(t *testing.T) {
	work := workFolder(t)
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet().configure()
	s, err := k.link.OpenChannel(within(t), link.FilesChannel, "f")
	if err != nil {
		t.Fatal(err)
	}
	if err := link.WriteMessage(s, link.Put{Path: work}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Write(oneFile(t, "a", strings.Repeat("x", 100000))[:60000]); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the files wait", func() bool { all, _ := os.ReadDir(work); return len(all) == 1 })
	s.Reset(0)
	eventually(t, "nothing is left", func() bool { all, _ := os.ReadDir(work); return len(all) == 0 && p.machine.count() == 0 })
}

func TestARequestAboutFilesThatIsNone(t *testing.T) {
	for name, b := range map[string][]byte{
		"an answer":           {0, 0, 0, 3, 0x71, '{', '}'},
		"a start":             {0, 0, 0, 3, 2, '{', '}'},
		"files without a put": oneFile(t, "a", "x"),
		"a path that climbs":  append([]byte{0, 0, 0, 20, 0x21}, `{"path":"/a/../b"}`+" "...),
		"more after a get":    append([]byte{0, 0, 0, 16, 0x22}, `{"path":"/etc"} `...),
	} {
		t.Run(name, func(t *testing.T) {
			k := startPod(t, &fakeMachine{}, nil).keeper.greet().configure()
			s, err := k.link.OpenChannel(within(t), link.FilesChannel, "f")
			if err != nil {
				t.Fatal(err)
			}
			if name == "more after a get" {
				b = append(b, 1, 2, 3)
			}
			if _, err := s.Write(b); err != nil {
				t.Fatal(err)
			}
			k.wantFault()
		})
	}
}

func TestTheFolderOfTheGuest(t *testing.T) {
	dir := t.TempDir()
	open := filepath.Join(dir, "open")
	if err := errors.Join(os.Mkdir(open, 0o755), os.Symlink(dir, dir+"/link")); err != nil {
		t.Fatal(err)
	}
	for path, ok := range map[string]bool{dir + "/a/b": true, open: false, dir + "/link": false} {
		if err := ownFolder(path); (err == nil) != ok {
			t.Errorf("%s: %v", path, err)
		}
	}
}

// The process has given its whole answer and the keeper is slow. A stop must not take it for one that still runs.
func TestAStopWhileAnAnswerWaits(t *testing.T) {
	work := workFolder(t)
	if err := os.Mkdir(work, 0o755); err != nil {
		t.Fatal(err)
	}
	content := strings.Repeat("x", 532<<10) // more than the stream holds on both sides; the rest fits into a pipe
	if err := os.WriteFile(work+"/a", []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	p := startPod(t, &fakeMachine{}, nil)
	k := p.keeper.greet().configure()
	s := k.request("slow", link.Get{Path: work}, nil)
	eventually(t, "the process was waited for", func() bool { return p.machine.waitedFiles() == 1 })
	k.send(link.Stop{})
	want[link.Stopped](k)
	got := ""
	if err := link.ReadFiles(s, link.GuestSide, 0, func(*link.Tree) error { return nil }, func(_ link.Entry, r io.Reader) error {
		b, err := io.ReadAll(r)
		got = string(b)
		return err
	}); err != nil || got != content {
		var said *link.FailedError
		_ = errors.As(err, &said)
		t.Errorf("%d bytes, %v, %+v", len(got), err, said)
	}
}

// The program can stop the process for files, since both have one user. It is ended all the same.
func TestAStoppedProcessForFiles(t *testing.T) {
	work := workFolder(t)
	for name, m := range map[string]link.Message{
		"put": link.Put{Path: work}, "get": link.Get{Path: work},
		"put-all": link.Put{Path: work}, // all bytes came before the keeper gives up
	} {
		t.Run(name, func(t *testing.T) {
			p := startPod(t, &fakeMachine{}, func(c *Config) { c.Files = []string{os.Args[0], "stopped"} })
			k := p.keeper.greet().configure()
			s, err := k.link.OpenChannel(within(t), link.FilesChannel, "f")
			if err != nil {
				t.Fatal(err)
			}
			if err := link.WriteMessage(s, m); err != nil {
				t.Fatal(err)
			}
			if name == "put-all" {
				if _, err := s.Write(oneFile(t, "a", "x")); err != nil {
					t.Fatal(err)
				}
				_ = s.CloseWrite()
			}
			eventually(t, "the process is there", func() bool { return p.machine.count() == 1 })
			time.Sleep(100 * time.Millisecond)
			s.Reset(0)
			eventually(t, "the process is gone", func() bool { return p.machine.count() == 0 })
		})
	}
}

func TestThePatchOfASHA256Clone(t *testing.T) {
	work := workFolder(t)
	if err := errors.Join(os.Mkdir(work, 0o755), os.WriteFile(work+"/a", []byte("one\n"), 0o600)); err != nil {
		t.Fatal(err)
	}
	k := startPod(t, &fakeMachine{}, func(c *Config) { c.Files = []string{os.Args[0], "cloned"} }).keeper.greet().configure()
	if m, code := k.answer("clone", link.Clone{Path: work, URL: "https://git.example/a"}, nil); code != "" {
		t.Fatalf("%+v", m)
	}
	if m, _ := k.answer("base", link.Base{Path: work}, nil); m != (link.Done{}) {
		t.Fatalf("%+v", m)
	}
	if err := os.Remove(work + "/a"); err != nil {
		t.Fatal(err)
	}
	got := k.fetch("patch", link.Result{Form: link.PatchForm})[link.PatchName]
	if !strings.Contains(got, ".."+strings.Repeat("0", 64)+" ") && !strings.Contains(got, ".."+strings.Repeat("0", 64)+"\n") {
		t.Errorf("the names are not those of SHA-256: %s", got)
	}
}
