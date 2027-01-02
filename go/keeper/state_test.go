package keeper

import (
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/agentdef"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	sessionOne = "0199a213-81c0-7800-8aa1-bbab2a035a53"
	sessionTwo = "0199a213-81c0-7800-8aa1-bbab2a035a54"
)

func definitionOf(t *testing.T, id string) *agentdef.Definition {
	t.Helper()
	data, err := os.ReadFile(agentsHere + "/" + id + ".json")
	if err != nil {
		t.Fatal(err)
	}
	d, err := agentdef.Read(data)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// boxOf answers with the files of a machine, by folder, and keeps what it is given.
type boxOf struct {
	folders map[string]map[string]string
	put     map[string]string
}

func (b *boxOf) answer(m link.Message, s *link.Stream) {
	switch m := m.(type) {
	case link.Get:
		files, there := b.folders[m.Path]
		if !there {
			tell(s, link.Failed{Code: link.FailedNotFound, Error: "there is no such path"})
			return
		}
		var list []link.Entry
		contents := ""
		for _, p := range slices.Sorted(func(yield func(string) bool) {
			for p := range files {
				if !yield(p) {
					return
				}
			}
		}) {
			list = append(list, aFile(p, files[p]))
			contents += files[p]
		}
		if int64(len(contents)) > m.MaxBytes {
			tell(s, link.Failed{Code: link.FailedTooLarge, Error: "it is too large"})
			return
		}
		var all []link.Message
		if len(list) > 0 {
			all = append(all, link.Entries{Entries: list})
		}
		for at := range slices.Chunk([]byte(contents), 64<<10) {
			all = append(all, link.Data{Bytes: at})
		}
		sum := sha512.Sum384([]byte(contents))
		tell(s, append(all, link.End{Digest: hex.EncodeToString(sum[:])})...)
	case link.Put:
		err := link.ReadFiles(s, link.KeeperSide, 0, func(*link.Tree) error { return nil }, func(e link.Entry, r io.Reader) error {
			c, err := io.ReadAll(r)
			b.put[m.Path+"/"+e.Path] = string(c)
			return err
		})
		if err != nil {
			tell(s, link.Failed{Code: link.FailedOther, Error: err.Error()})
			return
		}
		tell(s, link.Done{})
	}
}

func lineAt(stamp, text string) string {
	return `{"type":"user","timestamp":"` + stamp + `","text":"` + text + `"}` + "\n"
}

// The files and the conversation of each agent come back as they were, and the agent starts with the session that was written last.
func TestAStateComesBack(t *testing.T) {
	for id, folder := range map[string]string{"claude-code": ".claude/projects/-workspace/", "codex": ".codex/sessions/2027/01/02/rollout-2027-01-02T03-04-05-"} {
		t.Run(id, func(t *testing.T) {
			d := definitionOf(t, id)
			root, name, _ := strings.Cut(strings.TrimPrefix(folder, "."), "/")
			part, name, _ := strings.Cut(name, "/")
			persist := "/home/agent/." + root + "/" + part
			b := &boxOf{put: map[string]string{}, folders: map[string]map[string]string{
				persist: {
					name + sessionOne + ".jsonl": lineAt("2027-01-02T03:04:05.000Z", "older"),
					name + sessionTwo + ".jsonl": lineAt("2027-01-02T04:04:05.000Z", "newer") + lineAt("2027-01-02T01:00:00Z", "a late line"),
					"auth.json":                  "a sign-in",
				},
				DefaultDir: {"Main.go": "one", "main.go": "two", ".git/HEAD": "ref"},
			}}
			g := newFilesGuest(t, nil, b.answer)
			var state []byte
			left, err := g.saveState(t.Context(), d, 1<<20, nil, func(r io.Reader) (err error) {
				state, err = io.ReadAll(r)
				return err
			})
			if err != nil || left != 1 {
				t.Fatal(left, err)
			}
			if strings.Contains(read(t, state), "a sign-in") {
				t.Error("the state holds a file for a sign-in")
			}
			session, said, err := g.restoreState(t.Context(), d, 1<<20, bytes.NewReader(state))
			if err != nil || session != sessionTwo {
				t.Fatal(session, err)
			}
			want := map[string]string{DefaultDir + "/Main.go": "one", DefaultDir + "/main.go": "two", DefaultDir + "/.git/HEAD": "ref"}
			for p, content := range b.folders[persist] {
				if p != "auth.json" {
					want[persist+"/"+p] = content
				}
			}
			if len(b.put) != len(want) {
				t.Errorf("%q", b.put)
			}
			for p, content := range want {
				if b.put[p] != content {
					t.Errorf("%s is %q", p, b.put[p])
				}
			}
			if said.Attrs["via"] != "state" || said.Attrs["files"] != int64(5) {
				t.Errorf("%+v", said)
			}

			// Another agent, a newer version, and too little room are refused with their reason.
			for why, change := range map[string]func(*agentdef.Definition) int64{
				"another agent":            func(d *agentdef.Definition) int64 { d.ID = "other"; return 1 << 20 },
				"older version 0.9":        func(d *agentdef.Definition) int64 { d.Install.Version = "0.9"; return 1 << 20 },
				"larger than this run has": func(*agentdef.Definition) int64 { return 10 },
			} {
				other := definitionOf(t, id)
				most := change(other)
				var no *run.Error
				if _, _, err := g.restoreState(t.Context(), other, most, bytes.NewReader(state)); !errors.As(err, &no) || no.Code != run.NotOffered || !strings.Contains(no.Message, why) {
					t.Errorf("%s: %v", why, err)
				}
			}
		})
	}
}

func TestAStateThatIsNotKept(t *testing.T) {
	d := definitionOf(t, "claude-code")
	const projects = "/home/agent/.claude/projects"
	const placeholder = "sk-ant-api03-aviary-placeholder-0123456789abcdef"
	file := "-workspace/" + sessionOne + ".jsonl"
	long := strings.Repeat("x", 1<<20-20)
	for name, one := range map[string]struct {
		session, why string
		most         int64
	}{
		"a key":                       {"my key is sk-ant-api03-" + strings.Repeat("aB3_", 20), "looks like a key", 0},
		"a key at the border":         {long + " ghp_" + strings.Repeat("aB3d", 9) + long, "looks like a key", 0},
		"a private key":               {`-----BEGIN OPENSSH PRIVATE KEY-----\nabc`, "looks like a key", 0},
		"the placeholder of the run":  {"ANTHROPIC_API_KEY=" + placeholder, "", 0},
		"words that are close to one": {"task-management-and-risk-assessment-of-everything sk-ant AKIA1234", "", 0},
		"too large":                   {strings.Repeat("y", 4<<10), "larger than", 2 << 10},
	} {
		t.Run(name, func(t *testing.T) {
			b := &boxOf{folders: map[string]map[string]string{projects: {file: one.session}, DefaultDir: {}}}
			g := newFilesGuest(t, nil, b.answer)
			most := one.most
			if most == 0 {
				most = 16 << 20
			}
			_, err := g.saveState(t.Context(), d, most, []string{placeholder}, func(r io.Reader) error { _, err := io.Copy(io.Discard, r); return err })
			var no notKept
			if one.why == "" && err != nil || one.why != "" && (!errors.As(err, &no) || !strings.Contains(string(no), one.why)) {
				t.Error(err)
			}
		})
	}
	t.Run("no conversation", func(t *testing.T) {
		b := &boxOf{folders: map[string]map[string]string{DefaultDir: {"a": "b"}}}
		if _, err := newFilesGuest(t, nil, b.answer).saveState(t.Context(), d, 1<<20, nil, func(io.Reader) error { return nil }); err != notKept("the agent wrote no conversation") {
			t.Error(err)
		}
	})
}

// The log says why there is no state, and how a request that cannot go on ends.
func TestTheLogAboutStates(t *testing.T) {
	var said []run.Record
	s := &saver{record: func(_ context.Context, r run.Record) error { said = append(said, r); return nil }}
	for why, want := range map[run.Cause]string{run.MachineLost: "the machine was lost", run.KeeperLost: "the keeper was told to end"} {
		said = nil
		if err := s.keep(t.Context(), why); err != nil || len(said) != 1 || said[0].Attrs["reason"] != want {
			t.Errorf("%s: %+v %v", why, said, err)
		}
	}
	for _, one := range []struct {
		a, b string
		want bool
	}{{"2.1.358", "2.1.357", true}, {"2.1.358", "2.1.358", false}, {"2.1.9", "2.1.10", false}, {"2.2", "2.1.9", true}, {"", "1", false}} {
		if newer(one.a, one.b) != one.want {
			t.Errorf("newer(%q, %q)", one.a, one.b)
		}
	}
}

func TestARunThatCannotGoOn(t *testing.T) {
	body := strings.Replace(agentBody("claude-code", "terminal", "", ""), `"life"`, `"resumes":"run_01ARYZ6S410000000000000001","life"`, 1)
	b := newBench(t, body, &guest{}, withAgents)
	b.over()
	if f := b.run.Failure; b.run.State != run.Failed || f == nil || f.Code != run.NotOffered || !strings.Contains(f.Message, "no saved state of it for you") {
		t.Errorf("%+v %+v", b.run, f)
	}
	if text := b.core.text(); !strings.Contains(text, `"failure":"not_offered"`) || !strings.Contains(text, "no saved state of it for you") {
		t.Error("the log does not say why")
	}
}
