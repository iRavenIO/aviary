package keeper

import (
	"bytes"
	"context"
	"os"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	aCommit   = "0123456789012345678901234567890123456789"
	cloneBody = `{"program":{"kind":"command","argv":["x"]},"interaction":"none","life":"task","inputs":{"files":{"kind":"git","url":"https://Git.example.com/a/b.git","commit":"` + aCommit + `"}},"results":{"changes":true}}`
)

// A run that clones, and gives its changes back.
func TestARunWithAClone(t *testing.T) {
	t.Parallel()
	var b *bench
	ready := make(chan struct{})
	var asked []string
	g := &guest{
		files: func(g *guest, m link.Message, s *link.Stream) {
			<-ready
			switch m := m.(type) {
			case link.Clone:
				asked = append(asked, "clone")
				g.mu.Lock()
				if g.start != nil {
					t.Error("the program runs before the clone")
				}
				g.mu.Unlock()
				// It never comes when the driver does this first.
				eventually(t, "the record of the start", func() bool { return strings.HasPrefix(b.core.words(), "start") })
				for _, h := range []string{"proxy", "injector"} {
					eventually(t, "the rule at the "+h, func() bool { return strings.HasSuffix(b.h.ends[h].kinds(), "start allow-rule allow-rule") })
				}
				tell(s, link.Cloned{Commit: m.Commit})
			case link.Base:
				asked = append(asked, "base")
				tell(s, link.Done{})
			case link.Result:
				asked = append(asked, m.Form)
				if m.Form == link.PatchForm {
					tellFiles(s, []link.Entry{aFile(link.PatchName, "a patch")}, "a patch")
					return
				}
				tellFiles(s, []link.Entry{aFile("new", "one")}, "one")
			}
		},
		onStart: func(g *guest, _ link.Start) {
			for _, h := range []string{"proxy", "injector"} {
				eventually(t, "the end of the rule at the "+h, func() bool {
					return strings.HasSuffix(b.h.ends[h].kinds(), "remove-rule remove-rule")
				})
			}
			g.run("", "", 0)
		},
	}
	b = newBench(t, cloneBody, g, nil)
	close(ready)
	b.over()
	if b.run.State != run.Completed || strings.Join(asked, " ") != "clone base patch changes" {
		t.Fatalf("%s %v: %v", b.run.State, b.err, asked)
	}
	if got := strings.Join(b.core.order, " "); got != "patch changes result.json" {
		t.Errorf("result.json says that there is a result, so it comes last: %s", got)
	}
	if got := string(b.core.files["result/patch"]); got != "a patch" {
		t.Errorf("the patch at the core: %q", got)
	}
	if got := read(t, b.core.files["result/changes"]); !strings.Contains(got, "new=one") {
		t.Errorf("the changes at the core: %q", got)
	}
	for _, l := range b.core.records() {
		if l.Kind == "file" && (l.Attrs["commit"] != aCommit || l.Attrs["url"] != "https://Git.example.com/a/b.git") {
			t.Errorf("%+v", l)
		}
	}
	if !strings.Contains(b.core.text(), `"via":"clone"`) {
		t.Error("the clone is not in the log")
	}
}

// The keeper tells the injector for which rules it may use the login. It has none itself, and the machine hears nothing.
func TestAPrivateClone(t *testing.T) {
	t.Parallel()
	for _, private := range []bool{true, false} {
		body := strings.Replace(cloneBody, `"changes":true`, `"changes":false`, 1)
		if private {
			body = strings.Replace(body, `"kind":"git"`, `"kind":"git","kubernetes_secret":{"name":"a","key":"b"}`, 1)
		}
		b := newBench(t, body, &guest{onStart: stays, files: func(_ *guest, m link.Message, s *link.Stream) {
			if c, ok := m.(link.Clone); ok {
				tell(s, link.Cloned{Commit: c.Commit})
			}
		}}, nil)
		b.until(run.Running)
		e := b.h.ends["injector"]
		e.mu.Lock()
		rules, there := e.got[0].Body["cloneRules"]
		e.mu.Unlock()
		if there != private || private && len(rules.([]any)) != 2 {
			t.Errorf("private %v: %v", private, rules)
		}
		if strings.Contains(b.core.text(), "kubernetes") {
			t.Error("the name of the Secret is in the log")
		}
		b.cancel()
		b.over()
	}
}

func TestTheRulesOfAClone(t *testing.T) {
	t.Parallel()
	rules, err := cloneRules(run.FilesInput{URL: "https://Git.example.com:8443/a/b.git/"})
	if err != nil || len(rules) != 2 || rules[0].Paths[0] != "/a/b.git/info/refs" || rules[1].Paths[0] != "/a/b.git/git-upload-pack" ||
		rules[0].Host != "git.example.com" || rules[0].Port != 8443 || rules[0].Methods[0] != "GET" || rules[1].Methods[0] != "POST" {
		t.Errorf("%+v %v", rules, err)
	}
	for _, bad := range []string{
		"http://a.example/r", "https://a.example/**", "https://a.example/*/r", "https://a.example/a%2fb", "https://u:p@a.example/r",
		"https://a.example/", "https://a.example/r?x=1", "https://*.example/r", "https:///r",
	} {
		if rules, err := cloneRules(run.FilesInput{URL: bad}); err == nil {
			t.Errorf("%s: %+v", bad, rules)
		}
	}
}

// What a run cannot have is refused before anything starts, and says why.
func TestACloneThatIsNotOffered(t *testing.T) {
	t.Parallel()
	req, _, err := run.ParseRequest([]byte(strings.Replace(cloneBody, `"results"`, `"settings":{"run.network.mode":"blocked"},"results"`, 1)))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := (settings{most: 60}).Fold(context.Background(), req); err == nil {
		t.Error("a clone without a network")
	}
}

// An upload goes over the disk, begins anew when it is asked to, and leaves nothing behind.
func TestAnArchiveOnTheDisk(t *testing.T) {
	t.Parallel()
	s, _, _ := testStore(t)
	ctx := context.Background()
	big := bytes.Repeat([]byte("a"), run.MaxEnvironmentBytes+1)
	for _, w := range []struct {
		at  int64
		b   []byte
		bad bool
	}{{0, []byte("wrong and long"), false}, {0, []byte("on"), false}, {3, []byte("x"), true}, {-1, []byte("x"), true}, {2, []byte("e"), false}, {3, big, false}} {
		if err := s.WriteInput(ctx, run.InputFiles, w.at, w.b); (err != nil) != w.bad {
			t.Errorf("at %d: %v", w.at, err)
		}
	}
	r, err := s.ReadInput(ctx, run.InputFiles)
	if err != nil {
		t.Fatal(err)
	}
	var got bytes.Buffer
	_, _ = got.ReadFrom(r)
	_ = r.Close()
	if got.String() != "one"+string(big) {
		t.Errorf("%d bytes, %.10q", got.Len(), got.String())
	}
	if err := s.DropInputs(ctx); err != nil {
		t.Error(err)
	}
	if _, err := os.Stat(s.archive()); !os.IsNotExist(err) {
		t.Errorf("the archive is still there: %v", err)
	}
}
