package remote

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/client"
)

const publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJdD7y3aLq454yWBdwLWbieU1ebz9/cu7/QEXn9OIeZJ"

func TestALineIsMade(t *testing.T) {
	t.Parallel()
	d, dir, state := start(t), filepath.Join(t.TempDir(), "project"), filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	var made madeLine
	d.answer("new-line", m{"sign_with": publicKey + " a person", "model": m{"agent": "codex", "slot": "s", "choice": "c"}, "folder": m{"dir": dir, "state": state, "exclude": []string{"big"}}}, &made)
	if made.Line.SSHKey != publicKey || !slices.Equal(made.Line.Channels, []string{"sign", "model", "files"}) || !strings.HasPrefix(made.Line.Pin, "sha384:") {
		t.Errorf("%+v", made.Line)
	}
	var kept client.KeptLine
	if err := json.Unmarshal(made.Kept, &kept); err != nil {
		t.Fatal(err)
	}
	if len(kept.Key) == 0 || len(kept.SignWith) == 0 || kept.Model.Agent != "codex" || filepath.Base(kept.Folder.Dir) != "project" || kept.Folder.Exclude[0] != "big" {
		t.Error("something of the line is not kept")
	}
	d.refused("new-line", m{"sign_with": "-----BEGIN OPENSSH PRIVATE KEY-----"}, "failed")
	d.refused("new-line", m{}, "failed")
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	d.refused("new-line", m{"folder": m{"dir": home, "state": state}}, "failed")

	d.answer("choose", m{"folder": kept.Folder, "take": "run", "paths": []string{"a"}}, nil)
	d.refused("choose", m{"folder": kept.Folder, "take": "both"}, "failed")
	var still undone
	d.answer("undo-folder", m{"folder": kept.Folder}, &still)
	if len(still.Kept) != 0 {
		t.Errorf("%+v", still)
	}
}

func TestAReplyIsForALineOnly(t *testing.T) {
	t.Parallel()
	d := start(t)
	d.answer("new-key", m{}, nil)
	d.say("reply", 1, m{"question": 1}) // late, and no fault
	d.answer("new-key", m{}, nil)
	d.say("reply", 9, m{"question": 1})
	if err := <-d.ended; !errors.Is(err, errForm) {
		t.Errorf("a reply to a request that nobody made: %v", err)
	}
	d.ended <- nil
}

// answered lets do ask, and gives the daemon's reply to its one question.
func answered(t *testing.T, kind string, r reply, do func(ctx context.Context, c *call)) (body string) {
	t.Helper()
	near, far := net.Pipe()
	defer near.Close()
	c := &call{s: &Server{out: &writer{w: far}}, id: 7, kind: "line"}
	over := make(chan struct{})
	go func() { defer close(over); do(t.Context(), c) }()
	b, err := readFrame(near)
	if err != nil {
		t.Fatal(err)
	}
	e, err := readEnvelope(b)
	if err != nil || e.Type != kind || e.ID != 7 {
		t.Fatalf("%s %d %v", e.Type, e.ID, err)
	}
	c.replied(reply{Question: 99, Answer: "session", Known: "same"}) // to a question that was never asked
	r.Question = 1
	c.replied(r)
	c.replied(r) // twice
	<-over
	return string(e.Body)
}

func TestTheDaemonAnswersTheQuestionsOfALine(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		r    reply
		want client.HostKnown
	}{
		"known":              {reply{Known: "same"}, client.HostSame},
		"never seen":         {reply{Known: "unknown"}, client.HostUnknown},
		"another word":       {reply{Known: "sure"}, client.HostOther},
		"nothing":            {reply{}, client.HostOther},
		"the daemon failed":  {reply{Known: "same", Failed: true}, client.HostOther},
		"under another name": {reply{Known: "elsewhere"}, client.HostElsewhere},
	} {
		answered(t, "ask-host", c.r, func(ctx context.Context, l *call) {
			if got := l.known(ctx, "host", []byte{1}); got != c.want {
				t.Errorf("%s: %v", name, got)
			}
		})
	}
	asked := answered(t, "ask-sign", reply{Answer: "once"}, func(ctx context.Context, c *call) {
		if got := c.person(ctx, client.SignQuestion{User: "git", Host: "h", HostElsewhere: true}); got != "once" {
			t.Error(got)
		}
	})
	if !strings.Contains(asked, `"host_elsewhere":true`) || !strings.Contains(asked, `"host_checked":false`) {
		t.Error(asked)
	}
	answered(t, "ask-sign", reply{Answer: "session", Failed: true}, func(ctx context.Context, c *call) {
		if got := c.person(ctx, client.SignQuestion{}); got != "" {
			t.Errorf("a failed question was answered with %q", got)
		}
	})
	answered(t, "ask-agent", reply{Data: []byte("signature")}, func(ctx context.Context, c *call) {
		if got, err := c.agent(ctx, []byte{13}); err != nil || string(got) != "signature" {
			t.Error(string(got), err)
		}
	})
	answered(t, "ask-sign-in", reply{Token: "t", Account: "a"}, func(ctx context.Context, c *call) {
		if got, err := c.signIn(ctx); err != nil || got.Token != "t" || got.Account != "a" {
			t.Error(err)
		}
	})
	for _, r := range []reply{{Over: true, Token: "t"}, {}} {
		answered(t, "ask-sign-in", r, func(ctx context.Context, c *call) {
			if _, err := c.signIn(ctx); !errors.Is(err, client.ErrSignInOver) {
				t.Error(err)
			}
		})
	}
}

// A question that the run does not need any more is taken back, so that no dialog stays.
func TestAQuestionIsTakenBack(t *testing.T) {
	t.Parallel()
	near, far := net.Pipe()
	defer near.Close()
	c := &call{s: &Server{out: &writer{w: far}}, id: 7, kind: "line"}
	ctx, stop := context.WithCancel(t.Context())
	defer stop()
	got := make(chan string, 1)
	go func() { got <- c.person(ctx, client.SignQuestion{Git: true}) }()
	for _, kind := range []string{"ask-sign", "question-over"} {
		b, err := readFrame(near)
		if err != nil {
			t.Fatal(err)
		}
		if e, err := readEnvelope(b); err != nil || e.Type != kind || !strings.Contains(string(e.Body), `"question":1`) {
			t.Fatalf("%s %s %v", e.Type, e.Body, err)
		}
		stop()
	}
	if a := <-got; a != "" {
		t.Errorf("answered with %q", a)
	}
	if len(c.questions.open) != 0 {
		t.Error("the question is still open")
	}
}
