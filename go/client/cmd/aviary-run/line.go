package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/line/sign"
	"github.com/iRavenIO/aviary/go/record"
)

// mostLineFile is the size of a file of a line, which is far smaller.
const mostLineFile = 64 << 10

// keeping is the line of a run that is being made.
type keeping struct {
	to      string
	own     tls.Certificate
	asked   client.Line
	signers []byte
	model   *client.KeptModel
	folder  *client.KeptFolder
}

// wantsLine gives the line that the command line asks for, or nil.
func (o *options) wantsLine(model *client.KeptModel) (*keeping, error) {
	none := o.signWith == "" && model == nil && o.live == ""
	if len(o.leave) > 0 && o.live == "" {
		return nil, wrongf("--leave goes with --live")
	}
	if none && o.line == "" {
		return nil, nil
	}
	if none || o.line == "" {
		return nil, wrongf("--line names the file for the key of the line. It goes with --sign-with, the key that may sign, with --live, a folder of this machine, or with a --secret that is a sign-in of this machine")
	}
	out := &keeping{to: o.line, model: model}
	var channels []line.Channel
	var public string
	if o.signWith != "" {
		text, err := small(o.signWith, mostLineFile)
		if err != nil {
			return nil, wrong{err}
		}
		if bytes.Contains(text, []byte("PRIVATE KEY")) {
			return nil, wrongf("--sign-with takes the public half of the key, the file that ends with .pub")
		}
		key, good := client.PublicKey(string(text))
		if !good {
			return nil, wrongf("--sign-with: there is no public SSH key in %s", o.signWith)
		}
		channels, out.signers, public = append(channels, line.Sign), key, strings.Join(strings.Fields(string(text))[:2], " ")
	}
	if model != nil {
		channels = append(channels, line.Model)
	}
	if o.live != "" {
		if o.files != "" || o.clone != "" || o.resumes != "" {
			return nil, wrongf("--live does not go with --files, --clone or --resumes: the run takes its files from the folder")
		}
		var err error
		out.folder, err = client.NewKeptFolder(context.Background(), o.live, o.line+".files", append(slices.Clone(live.Local), o.leave...))
		if err != nil {
			return nil, wrong{fmt.Errorf("--live: %w", err)}
		}
		channels = append(channels, line.Files)
	}
	own, asked, err := client.NewLine(channels...)
	if err != nil {
		return nil, err
	}
	asked.SSHKey = public
	out.own, out.asked = own, *asked
	return out, nil
}

// wayOf finds the sign-in of this machine for a run, and reads it once, so that a person learns here and not in the run that there is
// none.
func (o *options) wayOf(ctx context.Context, model *client.KeptModel) (client.SignInWay, error) {
	app := o.app
	if app == "" {
		app = client.AppFolder
	}
	way, err := client.ReadSignInWay(app, model.Agent, model.Slot, model.Choice)
	if err != nil {
		return way, err
	}
	_, err = way.Read(ctx)
	return way, err
}

// save writes the file of the line. The first time it must not be there, so that no line of another run is lost.
func (k *keeping) save(run client.Run, first bool) error {
	kept, err := client.KeepLine(run, k.own, k.asked)
	if err != nil {
		return err
	}
	kept.SignWith, kept.Model, kept.Folder = k.signers, k.model, k.folder
	b, err := json.Marshal(kept)
	if err != nil {
		return err
	}
	to, how := k.to, os.O_WRONLY|os.O_CREATE|os.O_EXCL
	if !first {
		to += ".new"
	}
	f, err := os.OpenFile(to, how, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(append(b, '\n'))
	if err = errors.Join(err, f.Sync(), f.Close()); err == nil && !first {
		err = os.Rename(to, k.to)
	}
	if err != nil {
		_ = os.Remove(to)
	}
	return err
}

// stayAwake keeps a Mac that is on power from going to sleep by itself, until ctx or this program ends.
func stayAwake(ctx context.Context) error {
	if runtime.GOOS != "darwin" {
		return errors.New("--awake is for a Mac only")
	}
	keep := exec.CommandContext(ctx, "/usr/bin/caffeinate", "-s", "-w", strconv.Itoa(os.Getpid()))
	if err := keep.Start(); err != nil {
		return fmt.Errorf("this Mac cannot be kept awake: %w", err)
	}
	go func() { _ = keep.Wait() }()
	return nil
}

// keptLine reads a file that create wrote.
func keptLine(name string) (kept client.KeptLine, err error) {
	text, err := small(name, mostLineFile)
	if err != nil {
		return kept, wrong{err}
	}
	if err := json.Unmarshal(text, &kept); err != nil || !record.IsRunID(kept.Run) ||
		len(kept.SignWith) == 0 && kept.Model == nil && kept.Folder == nil {
		return kept, wrongf("%s is no file of a line, or its run was not made", name)
	}
	return kept, nil
}

// holdLine answers the questions of a run on this machine until it is stopped.
func (c *command) holdLine(ctx context.Context, args []string) (int, error) {
	if len(args) != 1 {
		return exitUsage, wrongf("give the file that create wrote with --line")
	}
	kept, err := keptLine(args[0])
	if err != nil {
		return exitUsage, err
	}
	answers := client.LineAnswers{}
	if kept.SignWith != nil {
		signer, code, err := c.signer(ctx, kept)
		if err != nil {
			return code, err
		}
		answers[line.Sign] = signer.Answer
		c.screen.say("run %s may ask for signatures with %s; stop this with Ctrl-C", kept.Run, sign.Fingerprint(kept.SignWith))
	}
	if kept.Model != nil {
		way, err := c.wayOf(ctx, kept.Model)
		if err != nil && !errors.Is(err, client.ErrSignInOver) { // that one is said when a call needs it
			return exitUnavailable, err
		}
		caller := &client.ModelCaller{Way: way, SignIn: way.Read, Told: func(call client.ModelCall) {
			if call.Why != "" {
				c.screen.say("run %s: %s %s: %s", kept.Run, call.Method, call.Path, call.Why)
			}
		}}
		answers[line.Model] = caller.Answer
		c.screen.say("the calls of run %s to its model use the sign-in %q; stop this with Ctrl-C, and the run stands still", kept.Run, way.Title)
	}
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	whole := func() bool { return true }
	if kept.Folder != nil {
		folder, done, err := c.openFolder(ctx, kept, args[0])
		if err != nil {
			return exitUnavailable, err
		}
		defer func() { stop(); _ = folder.Close() }()
		answers[line.Files], whole = folder.Answer, done
	}
	if c.awake {
		if err := stayAwake(ctx); err != nil {
			return exitUnavailable, err
		}
	}
	over := make(chan string, 1)
	go func() {
		state, err := c.States(ctx, kept.Run, func(state string) bool { return client.Run{State: state}.Ended() })
		if err == nil {
			over <- state
			stop()
		}
	}()
	err = c.TakeUp(ctx, kept, answers, func(up bool) {
		if up {
			c.screen.say("the line stands")
		} else if ctx.Err() == nil {
			c.screen.say("the line is broken; it is tried again")
		}
	})
	select {
	case state := <-over:
		c.screen.say("run %s is %s; its line is over", kept.Run, orNothing(state))
		if !whole() {
			c.screen.say("its last changes did not reach %q: aviary-run result %s gets them", kept.Folder.Dir, kept.Run)
		}
		return exitGood, nil
	default:
	}
	if ctx.Err() != nil {
		return exitGood, nil
	}
	return exitUnavailable, err
}

// signer signs with the key of the person, whom it asks each time.
func (c *command) signer(ctx context.Context, kept client.KeptLine) (*client.Signer, int, error) {
	socket := os.Getenv("SSH_AUTH_SOCK")
	if socket == "" {
		return nil, exitUsage, wrongf("there is no SSH agent: SSH_AUTH_SOCK is not set")
	}
	agent := client.SSHAgent(socket)
	if reply, err := agent(ctx, sign.List()); err != nil {
		return nil, exitUnavailable, fmt.Errorf("the SSH agent does not answer: %w", err)
	} else if keys, good := sign.Keys(reply); !good || !contains(keys, kept.SignWith) {
		return nil, exitUnavailable, fmt.Errorf("the SSH agent does not have the key %s: add it with ssh-add", sign.Fingerprint(kept.SignWith))
	}
	typed := make(chan string)
	go func() {
		defer close(typed)
		in := bufio.NewScanner(c.in)
		for in.Scan() {
			typed <- in.Text()
		}
	}()
	return &client.Signer{Key: kept.SignWith, Agent: agent, Known: client.KnownHost, Ask: func(ctx context.Context, q client.SignQuestion) string {
		return c.askToSign(ctx, kept.Run, q, typed)
	}}, exitGood, nil
}

func contains(keys [][]byte, key []byte) bool {
	for _, k := range keys {
		if bytes.Equal(k, key) {
			return true
		}
	}
	return false
}

// askToSign shows the question and reads the answer. What was typed before the question is no answer to it.
func (c *command) askToSign(ctx context.Context, run string, q client.SignQuestion, typed <-chan string) string {
	for waiting := true; waiting; {
		select {
		case _, more := <-typed:
			waiting = more
		default:
			waiting = false
		}
	}
	what := "sign a commit or a tag of Git. Which one cannot be seen here"
	if !q.Git {
		what = fmt.Sprintf("sign in as %s at %s", q.User, q.Host)
		switch {
		case q.HostChecked:
			what += fmt.Sprintf(". Your list of servers has its key %s", q.HostKey)
		case q.HostElsewhere:
			what += fmt.Sprintf(". Careful: your list of servers has its key %s under ANOTHER name, and this name is only what the place says", q.HostKey)
		default:
			what += fmt.Sprintf(". The name is what the place says: your list of servers does not have it. The server proved the key %s", q.HostKey)
		}
	}
	choices := "deny, once or session"
	if q.OnceOnly {
		choices = "deny or once"
	}
	c.screen.say("run %s asks to %s.", run, what)
	for {
		c.screen.say("Use the key %s? Type %s:", q.Key, choices)
		select {
		case <-ctx.Done():
			c.screen.say("nobody answered in time, or the run asks no more")
			return ""
		case text, more := <-typed:
			if !more {
				return ""
			}
			switch text = strings.TrimSpace(text); {
			case text == client.AnswerDeny, text == client.AnswerOnce, text == client.AnswerSession && !q.OnceOnly:
				return text
			}
		}
	}
}
