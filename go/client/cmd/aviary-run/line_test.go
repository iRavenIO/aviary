package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/client"
)

const publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f somebody"

func TestALineNeedsItsKeyAndItsFile(t *testing.T) {
	dir := t.TempDir()
	file := func(name, text string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	good, private := file("a.pub", publicKey), file("a", "-----BEGIN OPENSSH PRIVATE KEY-----\n")
	for name, one := range map[string]struct {
		o    options
		good bool
	}{
		"both":          {options{signWith: good, line: "x"}, true},
		"no file":       {options{signWith: good}, false},
		"no key":        {options{line: "x"}, false},
		"a private key": {options{signWith: private, line: "x"}, false},
		"no key in it":  {options{signWith: file("b", "hello world"), line: "x"}, false},
		"nothing there": {options{signWith: filepath.Join(dir, "none"), line: "x"}, false},
	} {
		if k, err := one.o.wantsLine(nil); (err == nil) != one.good || one.good != (k != nil) {
			t.Errorf("%s: %v", name, err)
		}
	}

	k, err := (&options{signWith: good, line: filepath.Join(dir, "line")}).wantsLine(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := k.save(client.Run{}, true); err != nil {
		t.Fatal(err)
	}
	if k.save(client.Run{}, true) == nil {
		t.Error("the file of another line was written over")
	}
	id := "run_01MBB9RJ00BAJ37A906N43DZ29"
	if err := k.save(client.Created(id, "sha384:x"), false); err != nil {
		t.Fatal(err)
	}
	text, _ := os.ReadFile(k.to)
	var kept client.KeptLine
	if err := json.Unmarshal(text, &kept); err != nil || kept.Run != id || kept.Asked != "sha384:x" || len(kept.SignWith) == 0 || len(kept.Key) == 0 {
		t.Errorf("%v: %+v", err, kept.Line)
	}
	if info, _ := os.Stat(k.to); info.Mode().Perm() != 0o600 {
		t.Errorf("others can read it: %v", info.Mode())
	}
}

// typesAlong types its next line each time that the question is shown, and goes away after the last.
type typesAlong struct {
	bytes.Buffer
	next  []string
	typed chan string
}

func (w *typesAlong) Write(b []byte) (int, error) {
	if bytes.Contains(b, []byte("Type ")) {
		if len(w.next) == 0 {
			close(w.typed)
		} else {
			w.typed <- w.next[0]
			w.next = w.next[1:]
		}
	}
	return w.Buffer.Write(b)
}

func TestThePersonAnswersTheQuestionThatIsShown(t *testing.T) {
	for name, one := range map[string]struct {
		q              client.SignQuestion
		early, typed   []string
		want, has, not string
	}{
		"another name":       {client.SignQuestion{User: "git", Host: "git.example", HostElsewhere: true}, nil, []string{"deny"}, "deny", "under ANOTHER name", "does not have it"},
		"a known server":     {client.SignQuestion{User: "git", Host: "github.com", HostChecked: true}, nil, []string{"session"}, "session", "git at github.com. Your list of servers has", "what the place says"},
		"an unknown server":  {client.SignQuestion{User: "git", Host: "github.com"}, nil, []string{"once"}, "once", "what the place says", "Your list of servers has"},
		"a commit":           {client.SignQuestion{Git: true}, nil, []string{" deny "}, "deny", "a commit or a tag", " at "},
		"not only Enter":     {client.SignQuestion{Git: true}, nil, []string{"", "yes", "once"}, "once", "", "session?"},
		"typed before":       {client.SignQuestion{Git: true}, []string{"session"}, []string{"deny"}, "deny", "", "\x00"},
		"no session allowed": {client.SignQuestion{Git: true, OnceOnly: true}, nil, []string{"session", "once"}, "once", "deny or once", "session"},
		"nobody there":       {client.SignQuestion{Git: true}, nil, nil, "", "", "\x00"},
	} {
		typed := make(chan string, 8)
		for _, text := range one.early {
			typed <- text
		}
		out := &typesAlong{next: one.typed, typed: typed}
		c := &command{screen: newScreen(out, out)}
		got := c.askToSign(context.Background(), "run_x", one.q, typed)
		if got != one.want || !strings.Contains(out.String(), one.has) || strings.Contains(out.String(), one.not) {
			t.Errorf("%s: %q after %s", name, got, out.String())
		}
	}
}
