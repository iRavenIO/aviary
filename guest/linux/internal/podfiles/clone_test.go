//go:build unix

package podfiles

import (
	"bytes"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"net/http/cgi"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
)

// TestMain is also the process that clones, since a clone moves into its folder.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "serve" {
		// Git then takes every folder for one of another user, as the volume of a pod is.
		gitEnv = append(gitEnv, "GIT_TEST_ASSUME_DIFFERENT_OWNER=1")
		os.Exit(serve(os.Stdin, os.Stdout, os.Args[2:], false))
	}
	os.Exit(m.Run())
}

type gitServer struct {
	t      *testing.T
	repo   string
	url    string
	cert   string
	asked  []string
	answer http.HandlerFunc // instead of git
	asking chan struct{}    // the client is given up when this gives something
}

func newGitServer(t *testing.T) *gitServer {
	t.Helper()
	dir := realDir(t)
	s := &gitServer{t: t, repo: filepath.Join(dir, "repo"), cert: filepath.Join(dir, "cert")}
	path, err := exec.Command(gitProgram, "--exec-path").Output()
	if err != nil {
		t.Skip("there is no git here")
	}
	backend := &cgi.Handler{
		Path: filepath.Join(strings.TrimSpace(string(path)), "git-http-backend"),
		Env:  []string{"GIT_PROJECT_ROOT=" + dir, "GIT_HTTP_EXPORT_ALL=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1"},
	}
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.asked = append(s.asked, r.URL.String())
		if s.answer != nil {
			s.answer(w, r)
			return
		}
		backend.ServeHTTP(w, r)
	}))
	t.Cleanup(server.Close)
	write(t, s.cert, string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})), 0o644)
	s.url = server.URL + "/repo/.git"
	write(t, s.repo+"/README", "hello\n", 0o644)
	s.git("init", "--quiet", "--initial-branch=main")
	s.commit("first")
	return s
}

func (s *gitServer) git(args ...string) string {
	s.t.Helper()
	out, err := gitHere(s.t, s.repo, args...)
	if err != nil {
		s.t.Fatalf("git %v: %s", args, out)
	}
	return out
}

func (s *gitServer) commit(name string) string {
	s.t.Helper()
	s.git("add", "--all", "--force")
	s.git("commit", "--quiet", "--message="+name)
	return s.git("rev-parse", "HEAD")
}

// clone runs a clone in a process of its own, with home as a home full of traps.
func (s *gitServer) clone(m link.Clone, more ...string) (done link.Cloned, notes []link.Note, code string) {
	s.t.Helper()
	if m.URL == "" {
		m.URL = s.url
	}
	var out bytes.Buffer
	cmd := exec.Command(os.Args[0], append([]string{"serve", "-c", "http.sslCAInfo=" + s.cert}, more...)...)
	cmd.Stdout = &out
	in, err := cmd.StdinPipe() // stays open, or the clone would be given up
	if err != nil {
		s.t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		s.t.Fatal(err)
	}
	message(s.t, in, m)
	over := make(chan struct{})
	go func() { _ = cmd.Wait(); close(over) }()
	select {
	case <-s.asking: // nil, and so never, unless the clone is to be given up
		_ = in.Close()
	case <-over:
	}
	<-over
	for {
		answer, err := link.ReadMessage(&out, link.FilesChannel, link.GuestSide)
		if err != nil {
			s.t.Fatalf("no answer: %v", err)
		}
		switch a := answer.(type) {
		case link.Entries:
			notes = append(notes, a.Notes...)
		case link.Cloned:
			return a, notes, ""
		case link.Failed:
			s.t.Logf("%s: %s", a.Code, a.Error)
			return done, nil, a.Code
		default:
			s.t.Fatalf("%T", answer)
		}
	}
}

func TestClone(t *testing.T) {
	s := newGitServer(t)
	first := s.git("rev-parse", "HEAD")
	s.git("checkout", "--quiet", "-b", "side")
	write(t, s.repo+"/side", "side\n", 0o755)
	second := s.commit("second")
	s.git("tag", "--annotate", "--message=x", "v1")
	s.git("checkout", "--quiet", "main")
	dir := realDir(t)
	for i, c := range []struct {
		ask  link.Clone
		want string
	}{
		{link.Clone{}, first},
		{link.Clone{Ref: "side"}, second},
		{link.Clone{Ref: "v1", Depth: 1}, second},
		{link.Clone{Commit: second}, second},
		{link.Clone{Ref: "side", Commit: second}, second},
	} {
		c.ask.Path = fmt.Sprintf("%s/%d/work", dir, i)
		got, notes, code := s.clone(c.ask)
		if code != "" || got.Commit != c.want || len(notes) != 0 {
			t.Errorf("%+v: %+v, %v, %q", c.ask, got, notes, code)
			continue
		}
		if head, _ := gitHere(t, c.ask.Path, "rev-parse", "HEAD"); head != c.want {
			t.Errorf("%+v: at %s", c.ask, head)
		}
		if out, _ := gitHere(t, c.ask.Path, "status", "--porcelain"); out != "" {
			t.Errorf("%+v: %s", c.ask, out)
		}
		if out, _ := gitHere(t, c.ask.Path, "rev-list", "--count", "HEAD"); c.ask.Depth == 1 && out != "1" {
			t.Errorf("%s commits came", out)
		}
	}
	for name, c := range map[string]link.Clone{
		"another commit":  {Ref: "main", Commit: second},
		"a full folder":   {Path: dir},
		"below a link":    {Path: filepath.Join(dir, "l", "work")},
		"a bad exclude":   {Exclude: []string{"[a"}},
		"no such branch":  {Ref: "none"},
		"no such commit":  {Commit: strings.Repeat("ab", 20)},
		"a sha256 commit": {Commit: strings.Repeat("ab", 32)},
	} {
		_ = os.Symlink(dir, filepath.Join(dir, "l"))
		if c.Path == "" {
			c.Path = filepath.Join(dir, strings.ReplaceAll(name, " ", "-"))
		}
		if _, _, code := s.clone(c); code == "" {
			t.Errorf("%s: it was cloned", name)
		}
	}
	for _, url := range s.asked {
		if strings.Contains(url, "receive-pack") {
			t.Errorf("it asked for %s", url)
		}
	}
}

// Everything in a repository that could start a program or lead to another address.
func TestAHostileRepository(t *testing.T) {
	s := newGitServer(t)
	dir := realDir(t)
	trap := filepath.Join(dir, "trap")
	run := "touch " + trap
	write(t, s.repo+"/.gitattributes", "* filter=x diff=x merge=x\nREADME filter=lfs\n", 0o644)
	write(t, s.repo+"/.gitconfig", "[core]\nfsmonitor = "+run+"\n", 0o644)
	write(t, s.repo+"/.lfsconfig", "[lfs]\nurl = https://elsewhere.example\n", 0o644)
	write(t, s.repo+"/.githooks/post-checkout", "#!/bin/sh\n"+run+"\n", 0o755)
	write(t, s.repo+"/hooks/post-checkout", "#!/bin/sh\n"+run+"\n", 0o755)
	write(t, s.repo+"/.gitmodules", "[submodule \"m\"]\npath = m\nurl = "+s.url+"\nupdate = !"+run+"\n", 0o644)
	symlink(t, "/etc", s.repo+"/out")
	s.git("add", "--all")
	s.git("update-index", "--add", "--cacheinfo", "160000,"+s.git("rev-parse", "HEAD")+",m")
	s.git("commit", "--quiet", "--message=hostile")

	// The home and the environment of the machine are full of the same.
	home := filepath.Join(dir, "home")
	write(t, home+"/.gitconfig", "[core]\nhooksPath = "+s.repo+"/hooks\nfsmonitor = "+run+"\n[credential]\nhelper = !"+run+
		"\n[filter \"x\"]\nsmudge = "+run+"\n[filter \"lfs\"]\nprocess = "+run+"\n[submodule]\nrecurse = true\n", 0o644)
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", home)
	t.Setenv("GIT_CONFIG_GLOBAL", home+"/.gitconfig")
	t.Setenv("GIT_CONFIG_SYSTEM", home+"/.gitconfig")
	t.Setenv("GIT_TEMPLATE_DIR", s.repo)
	t.Setenv("GIT_SSH_COMMAND", run)
	t.Setenv("GIT_ASKPASS", run)

	work := filepath.Join(dir, "work")
	if _, _, code := s.clone(link.Clone{Path: work}); code != "" {
		t.Fatal(code)
	}
	if b, _ := os.ReadFile(work + "/README"); string(b) != "hello\n" {
		t.Errorf("README is %q", b)
	}
	if got := names(t, work+"/m"); len(got) != 0 {
		t.Errorf("the submodule came: %v", got)
	}
	if _, err := os.Stat(work + "/.git/hooks"); err == nil {
		t.Error("there are hooks")
	}

	// A server that wants a name, or that sends the client on.
	elsewhere := 0
	other := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { elsewhere++ }))
	defer other.Close()
	for name, answer := range map[string]http.HandlerFunc{
		"password": func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("WWW-Authenticate", "Basic realm=x")
			w.WriteHeader(http.StatusUnauthorized)
		},
		"redirect": func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, other.URL+r.URL.String(), http.StatusFound)
		},
	} {
		s.answer = answer
		if _, _, code := s.clone(link.Clone{Path: filepath.Join(dir, name)}, "-c", "http.sslVerify=false"); code != link.FailedOther {
			t.Errorf("%s: %q", name, code)
		}
	}
	if elsewhere != 0 {
		t.Error("it went to another address")
	}
	if _, err := os.Lstat(trap); !os.IsNotExist(err) {
		t.Error("a program was run")
	}
}

func TestACloneNamesTheExcludedFiles(t *testing.T) {
	s := newGitServer(t)
	for name, content := range map[string]string{
		".env": "x", "a/.ENV.local": "x", ".env.example": "x", "a/server.pem": "x", "id_rsa_old": "x", ".netrc": "x",
		".npmrc": "//r/:_authToken=abc\n", "a/.npmrc": "//r/:_authToken=${TOKEN}\n", "b/.npmrc": "registry=x\n",
		"secrets/one": "x", "a/secrets/two": "x", "notes.md": "x",
	} {
		write(t, filepath.Join(s.repo, name), content, 0o644)
	}
	s.commit("files")
	dir := realDir(t)
	done, notes, code := s.clone(link.Clone{Path: dir + "/work", Exclude: []string{"/secrets/", "NOTES.*"}})
	got := []string{}
	for _, n := range notes {
		got = append(got, n.Path)
	}
	want := []string{".env", ".netrc", ".npmrc", "a/.ENV.local", "a/server.pem", "id_rsa_old", "notes.md", "secrets/one"}
	if code != "" || done.Excluded != len(want) || done.NoList || !slices.Equal(got, want) {
		t.Errorf("%+v, %v, %q", done, got, code)
	}
	if b, err := os.ReadFile(dir + "/work/.env"); string(b) != "x" {
		t.Errorf("a file on the list is gone: %v", err)
	}

	for i := range mostExcluded {
		write(t, fmt.Sprintf("%s/many/%d.pem", s.repo, i), "", 0o644)
	}
	s.commit("many")
	done, notes, code = s.clone(link.Clone{Path: dir + "/many", Depth: 1})
	if code != "" || len(notes) != 0 || !done.NoList || done.Excluded <= mostExcluded {
		t.Errorf("%+v, %d notes, %q", done, len(notes), code)
	}
}

func TestATokenFileThatCannotBeReadCounts(t *testing.T) {
	x, err := newExcludes(nil)
	if err != nil {
		t.Fatal(err)
	}
	if x.reason("a/.npmrc", func() (io.ReadCloser, error) { return nil, os.ErrPermission }) == "" {
		t.Error("it does not count")
	}
	big := strings.NewReader(strings.Repeat("a", 1<<20+1))
	if x.reason(".pypirc", func() (io.ReadCloser, error) { return io.NopCloser(big), nil }) == "" {
		t.Error("a large one does not count")
	}
}

// Whatever goes wrong, the folder is as it was, so that the next try finds it empty.
func TestACloneThatFailsLeavesNothing(t *testing.T) {
	s := newGitServer(t)
	s.git("checkout", "--quiet", "-b", "side")
	write(t, s.repo+"/side", "side\n", 0o644)
	other := s.commit("second")
	dir := realDir(t)
	if err := os.Mkdir(dir+"/there", 0o755); err != nil {
		t.Fatal(err)
	}
	write(t, dir+"/full/mine", "mine", 0o644)
	try := func(name string) {
		t.Helper()
		for _, path := range []string{dir + "/there", dir + "/new/deep/work"} {
			if _, _, code := s.clone(link.Clone{Path: path, Ref: "main", Commit: other}); code == "" {
				t.Errorf("%s: it was cloned", name)
			}
		}
		if got := names(t, dir); !slices.Equal(got, []string{"full", "full/mine", "there"}) {
			t.Errorf("%s: there is %v", name, got)
		}
	}
	try("another commit")
	if _, _, code := s.clone(link.Clone{Path: dir + "/full"}); code != link.FailedRefused {
		t.Errorf("a full folder: %q", code)
	}
	try("beside a full folder")

	// Given up while the server lets git wait.
	s.asking = make(chan struct{}, 10)
	over := make(chan struct{})
	defer close(over)
	s.answer = func(_ http.ResponseWriter, r *http.Request) {
		s.asking <- struct{}{}
		select {
		case <-over:
		case <-r.Context().Done():
		}
	}
	try("given up")
}
