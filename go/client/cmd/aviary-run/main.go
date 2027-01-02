// Command aviary-run starts a run at a place, follows it, takes its result, and checks its log.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/record"
	contract "github.com/iRavenIO/aviary/go/run"
)

// The exit codes. `create --follow` and `follow` give the status of the program instead when it ran to its end.
const (
	exitGood        = 0
	exitUsage       = 64
	exitUnavailable = 69
	exitFailed      = 70
	exitDeleted     = 71
)

const usage = `aviary-run starts a run at a place and gets back what came out.

  aviary-run create [options] -- <program> [argument]...
  aviary-run create --agent <name> --prompt-file <path> [options]
  aviary-run create --agent <name> --terminal [options]
  aviary-run status  [--json] <run>
  aviary-run follow  [--json] [--raw] <run>
  aviary-run attach  [--raw] <run>
  aviary-run change  --set <key=json>... <run>
  aviary-run line    [--awake] [--app <folder>] <file>
  aviary-run files   [--json] [--choose mac|run | --undo] <file> [<path>...]
  aviary-run requests [--json] <run>
  aviary-run answer  <run> <question> deny|once|session
  aviary-run control <run> mode|model|effort <value>
  aviary-run result  [--json] [--to <folder>] <run>
  aviary-run verify  [--json] [--to <file>] [--force] <run>
  aviary-run stop    [--json] <run>
  aviary-run remove-results [--json] <run>
  aviary-run key     [--json] --to <file>
  aviary-run secret set    <name> --host <host> [--replace] [--json]
  aviary-run secret remove <name> [--json]
  aviary-run secret rights <name> [--json]

Every command but key and files takes --place <file>, or the path in AVIARY_PLACE. The file has the address of
the place and the fingerprint of its core; the README shows one.

key makes the key for a session with a core, writes it to a new file, and prints the public key for the
publicKey of a RunAccess.

secret keeps a key for runs in a Secret of the namespace of a cluster's place, for requests to one host.
set asks for the value without showing it, or reads it from standard input; it is never an argument.
It writes over nothing; --replace gives a Secret that set made another value. remove deletes such a one.
rights prints the Role and RoleBinding that let Aviary read this one Secret, and changes nothing:
apply them with kubectl.

create:
  --files <file>          a tar archive in gzip that becomes the workspace
  --clone <url>           or a Git address that the machine clones; --ref names a branch or tag
  --env <NAME[=VALUE]>    a variable; without a value, the one of this program. Not for secrets
  --secret <what>         name=..,host=..,header=..[,format=..][,variable=..] or name=..,slot=..,choice=..
                          and then env=<NAME> or file=<path>, where the value is. Repeat host= for more.
                          Or from=<secret>, the key that secret set stored: then exactly one host=, a header=
                          and a variable=, and a format= ends with {secret}.
                          Or slot= and choice= alone, for a sign-in that another program of this machine keeps: it stays
                          here, and this machine makes the calls to the model. It needs --line
  --resumes <run>         an ended run of yours, with the same agent: this one goes on with its conversation and its files.
                          It takes no --files and no --clone
  --output <path>         a file or folder of the machine to collect at the end
  --set <key=json>        a setting, such as run.maxMinutes=30
  --cwd, --image, --level, --title, --label <name=value>
  --paused-status <n>     the exit status, 1 to 255, with which the program says that it waits for a person. The run then
                          ends as paused and not as exited
  --key <key>             the idempotency key; the same key never starts a second run
  --terminal              the program gets a terminal: see attach. Then a person can answer what it asks for
  --sign-with <file>      the public half (.pub) of the SSH key with which the run may ask for signatures. The key stays in the SSH
                          agent here. --line names a new file for the key of the line to this machine: see line
  --live <folder>         the run works on a live copy of this folder: its changes come here while it goes on, without a review,
                          and yours go to it. --leave <name> names what stays on its side, beside what often holds a secret and
                          what a build makes. It needs --line, and a program that you trust: see files
  --app <folder>          the folder Resources of the Aviary app, which says which calls may have a sign-in of this machine
  --follow                stay, show the output, and end with the status of the program

attach shows the terminal of a run that was made with --terminal, and types into it. Ctrl-] leaves, and the run goes on.
It lets text, colours and the cursor through and nothing that reaches further; --raw gives every byte.

line holds the line to a run that was made with --line, until the run ends or Ctrl-C. Each signature is asked for here, with
the server or Git as its use, and the SSH agent at SSH_AUTH_SOCK signs. This machine checks each question by itself. Without the
line the program that asked waits, and so does a call to the model with the sign-in of this machine. The file has the key of the line: remove it when the run is over.
It takes --app where create took it. With --awake this Mac does not go to sleep by itself while the line is held and it is on power.

files shows how far the live copy of a folder is, and what stays on its side. A file that both sides changed waits, and so do many
deletions at once: --choose mac or --choose run says which side is right, for the paths you name or for all. --undo gives the folder
back what it had before the run changed it, and leaves what you changed after the run did. Stop line first.

change gives a run that is going other network rules: run.network.mode, run.network.allow and run.network.deny, each with its
whole new value. All of it holds at once or none, and a connection that the new rules forbid is closed. requests shows the
hosts that the program was refused and a person may open; answer opens one for ten minutes (once) or for the rest of the
run (session), or denies it. The first answer holds. control changes the permission mode, the model or the effort of an agent.

remove-results takes the results and the saved states of an ended run of yours away for good. Its records stay, with the
prompts and answers in them, and so do copies in a backup of the place.

result writes the parts into the folder and unpacks and applies nothing. verify takes the log and checks it
here, with the pinned keys; it does not ask the place whether the log is good.

What the run writes is shown with every control character as an escape. --raw gives the bytes as they are,
which can control your terminal. --json gives one JSON object on a line.

Exit: 0 good, 64 wrong command line, 69 the place cannot be reached or said no, 70 the run failed or the
log or the output is not whole or not good, 71 the log was deleted and the core signed that. follow ends with the
program's own status when the program ran to its end or was stopped, and its output was shown or is not kept: 128 and the
number of the signal when a signal ended it.
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	os.Exit(run(ctx, os.Args[1:], os.Stdout, os.Stderr))
}

// wrong is a fault of the command line.
type wrong struct{ error }

func wrongf(format string, args ...any) error { return wrong{fmt.Errorf(format, args...)} }

type list []string

func (l *list) String() string { return strings.Join(*l, " ") }

func (l *list) Set(text string) error {
	*l = append(*l, text)
	return nil
}

type options struct {
	place, to                                                                string
	json, raw, force, staying, terminal, awake                               bool
	paused                                                                   int
	agent, prompt, files, clone, ref, cwd, image, level, title, key, resumes string
	signWith, line, app, live, choose                                        string
	env, secrets, outputs, settings, labels, leave                           list
	undo                                                                     bool
}

type command struct {
	*options
	*client.Client
	screen *screen
	in     io.Reader // what the person types
}

func run(ctx context.Context, args []string, out, err io.Writer) int {
	s := newScreen(out, err)
	code, trouble := start(ctx, args, s)
	if closed := s.close(); trouble == nil && closed != nil {
		trouble = fmt.Errorf("cannot write the answer: %w", closed)
	}
	if trouble == nil {
		return code
	}
	s.say("%s", trouble)
	var usage wrong
	var said *client.Error
	switch {
	case errors.As(trouble, &usage):
		return exitUsage
	case errors.As(trouble, &said) || code == exitUnavailable:
		return exitUnavailable
	}
	return exitFailed
}

func start(ctx context.Context, args []string, s *screen) (int, error) {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		s.answer("%s", strings.TrimSuffix(usage, "\n"))
		if len(args) == 0 {
			return exitUsage, nil
		}
		return exitGood, nil
	}
	o := &options{}
	if args[0] == "secret" {
		return (&command{options: o, screen: s}).secret(ctx, args[1:])
	}
	flags := flag.NewFlagSet(args[0], flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.StringVar(&o.place, "place", os.Getenv("AVIARY_PLACE"), "")
	flags.BoolVar(&o.json, "json", false, "")
	c := &command{options: o, screen: s, in: os.Stdin}
	var do func(context.Context, []string) (int, error)
	switch args[0] {
	case "create":
		for name, at := range map[string]*string{"agent": &o.agent, "prompt-file": &o.prompt, "files": &o.files, "clone": &o.clone,
			"ref": &o.ref, "cwd": &o.cwd, "image": &o.image, "level": &o.level, "title": &o.title, "key": &o.key,
			"resumes": &o.resumes, "sign-with": &o.signWith, "line": &o.line, "app": &o.app, "live": &o.live} {
			flags.StringVar(at, name, "", "")
		}
		for name, at := range map[string]*list{"env": &o.env, "secret": &o.secrets, "output": &o.outputs, "set": &o.settings, "label": &o.labels, "leave": &o.leave} {
			flags.Var(at, name, "")
		}
		flags.Func("paused-status", "", func(text string) (err error) {
			if o.paused, err = strconv.Atoi(text); err != nil || o.paused < 1 || o.paused > 255 {
				return errors.New("it is a number from 1 to 255")
			}
			return nil
		})
		flags.BoolVar(&o.staying, "follow", false, "")
		flags.BoolVar(&o.terminal, "terminal", false, "")
		flags.BoolVar(&o.raw, "raw", false, "")
		do = c.create
	case "status":
		do = one(c.status)
	case "stop":
		do = one(c.stop)
	case "remove-results":
		do = one(c.removeResults)
	case "follow":
		flags.BoolVar(&o.raw, "raw", false, "")
		do = one(c.follow)
	case "attach":
		flags.BoolVar(&o.raw, "raw", false, "")
		do = one(c.attach)
	case "line":
		flags.BoolVar(&o.awake, "awake", false, "")
		flags.StringVar(&o.app, "app", "", "")
		do = c.holdLine
	case "files":
		flags.StringVar(&o.choose, "choose", "", "")
		flags.BoolVar(&o.undo, "undo", false, "")
	case "requests":
		do = one(c.requests)
	case "answer":
		do = c.answerRequest
	case "control":
		do = c.control
	case "change":
		flags.Var(&o.settings, "set", "")
		do = c.change
	case "result":
		flags.StringVar(&o.to, "to", "", "")
		do = one(c.result)
	case "verify":
		flags.StringVar(&o.to, "to", "", "")
		flags.BoolVar(&o.force, "force", false, "")
		do = one(c.verify)
	case "key":
		flags.StringVar(&o.to, "to", "", "")
	default:
		return exitUsage, wrongf("there is no command %s; --help lists them", record.Quote(args[0]))
	}
	if err := flags.Parse(args[1:]); errors.Is(err, flag.ErrHelp) {
		s.answer("%s", strings.TrimSuffix(usage, "\n"))
		return exitGood, nil
	} else if err != nil {
		return exitUsage, wrong{err}
	}
	if o.json && o.raw {
		return exitUsage, wrongf("--json and --raw do not go together: the bytes are in the JSON")
	}
	s.json, s.raw = o.json, o.raw
	if args[0] == "key" {
		return c.newKey(flags.Args())
	}
	if args[0] == "files" {
		return c.files(ctx, flags.Args())
	}
	if o.place == "" {
		return exitUsage, wrongf("give the file of the place with --place or in AVIARY_PLACE")
	}
	place, err := client.ReadPlace(o.place)
	if err != nil {
		return exitUsage, wrong{err}
	}
	if c.Client, err = place.Open(); err != nil {
		return exitUsage, wrong{err}
	}
	return do(ctx, flags.Args())
}

// newKey makes the key of this client. It asks nobody, so it needs no place.
func (c *command) newKey(args []string) (int, error) {
	if c.to == "" || len(args) != 0 {
		return exitUsage, wrongf("give the new file for the key with --to")
	}
	public, err := client.NewKeyFile(c.to)
	if err != nil {
		return exitFailed, err
	}
	if c.json {
		c.screen.object(map[string]string{"public_key": public})
	} else {
		c.screen.answer("%s", public)
	}
	return exitGood, nil
}

func one(do func(context.Context, string) (int, error)) func(context.Context, []string) (int, error) {
	return func(ctx context.Context, args []string) (int, error) {
		if len(args) != 1 || !record.IsRunID(args[0]) {
			return exitUsage, wrongf("give the id of one run, after the options")
		}
		return do(ctx, args[0])
	}
}

func (c *command) create(ctx context.Context, args []string) (int, error) {
	what, err := c.job(args)
	if err != nil {
		return exitUsage, err
	}
	defer what.wipe()
	if what.model != nil {
		way, err := c.wayOf(ctx, what.model)
		if err != nil {
			return exitUnavailable, err
		}
		c.screen.say("the sign-in %q of this machine pays for the calls of this run to its model, and stays here", way.Title)
	}
	if what.line != nil && what.line.folder != nil {
		c.warnLive(what.line.folder)
	}
	switch {
	case what.line == nil:
		c.screen.say("this machine may be closed: the run goes on without it")
	case what.model != nil || what.line.folder != nil:
		c.screen.say("the run needs this machine: while `aviary-run line` does not run here it stands still, and it goes on by itself afterwards")
	default:
		c.screen.say("this machine may be closed: the run goes on without it, and only a program that asks for a signature waits for `aviary-run line`")
	}
	if what.line != nil {
		if err := what.line.save(client.Run{}, true); err != nil {
			return exitUsage, wrong{err}
		}
	}
	for _, name := range what.warnings {
		c.screen.say("--env %s looks like a key, and a variable is no place for one: see aviary-run secret set", name)
	}
	run, err := c.Create(ctx, what.request, c.key)
	if err != nil {
		if what.line != nil {
			_ = os.Remove(what.line.to)
		}
		return exitUnavailable, err
	}
	c.screen.say("run %s was created", run.ID)
	if what.line != nil {
		if err := what.line.save(run, false); err != nil {
			c.screen.say("run %s has no line: %s", run.ID, err)
			return exitUnavailable, errors.New("the file of the line cannot be written; stop the run and make it again")
		}
	}
	if err := c.supply(ctx, run, what); err != nil {
		c.screen.say("run %s does not have all it waits for; it ends by itself, or stop it", run.ID)
		return exitUnavailable, err
	}
	if c.staying {
		return c.follow(ctx, run.ID)
	}
	if c.json {
		c.screen.answer("%s", oneLine(run.Raw))
	} else {
		c.screen.answer("%s", run.ID)
	}
	return exitGood, nil
}

// supply sends what the run waits for. It sends only what this command line has, whatever the place asks for.
func (c *command) supply(ctx context.Context, run client.Run, what *job) error {
	id := run.ID
	if len(what.inputs) == 0 && len(what.values) == 0 {
		return nil
	}
	state, err := c.States(ctx, id, func(state string) bool { return state != "preparing" })
	if err != nil {
		return err
	}
	if state != "waiting" {
		return fmt.Errorf("the run is %s and takes no files, variables or secrets any more, so they were not sent", orNothing(state))
	}
	for _, name := range []string{"files", "environment", "prompt"} {
		if in, ok := what.inputs[name]; ok {
			if err := c.SendInput(ctx, id, name, in); err != nil {
				return fmt.Errorf("sending %s: %w", name, err)
			}
		}
	}
	sent := slices.DeleteFunc(slices.Clone(what.request.Secrets), func(s client.Secret) bool {
		_, there := what.values[s.Name] // one that stays on this machine has none
		return !there
	})
	return c.SendSecrets(ctx, run, sent, what.values)
}

func (c *command) status(ctx context.Context, id string) (int, error) {
	run, err := c.Get(ctx, id)
	if err != nil {
		return exitUnavailable, err
	}
	return exitGood, c.show(run)
}

func (c *command) stop(ctx context.Context, id string) (int, error) {
	run, err := c.Stop(ctx, id)
	if err != nil {
		return exitUnavailable, err
	}
	return exitGood, c.show(run)
}

func (c *command) removeResults(ctx context.Context, id string) (int, error) {
	gone, err := c.RemoveResults(ctx, id)
	if err != nil {
		return exitUnavailable, err
	}
	switch {
	case c.json:
		c.screen.object(map[string]any{"run": id, "removed_at": gone.RemovedAt, "by": gone.By, "files": gone.Files})
	case gone.Files == 0:
		c.screen.answer("%s has no results any more. Its records stay.", id)
	default:
		c.screen.answer("%s: %d files of results are removed. Its records stay.", id, gone.Files)
	}
	return exitGood, nil
}

func (c *command) show(run client.Run) error {
	if c.json {
		c.screen.answer("%s", oneLine(run.Raw))
		return nil
	}
	c.screen.answer("%s %s%s", run.ID, record.Show(run.State), record.Show(ending(run)))
	if run.Standby != nil {
		c.screen.answer("  stands still since %s, until the line to its Mac is back", record.Show(run.Standby.Since))
	}
	if run.WaitingFor != nil {
		for _, in := range run.WaitingFor.Inputs {
			c.screen.answer("  waits for %s: %s", record.Show(in.Input), record.Show(in.State))
		}
		for _, s := range run.WaitingFor.Secrets {
			c.screen.answer("  waits for the secret %s: %s", record.Show(s.Name), record.Show(s.State))
		}
	}
	return nil
}

func ending(run client.Run) string {
	out := ""
	if run.End != nil {
		out = ": " + run.End.Reason
		if run.End.Signal != "" {
			out += ", signal " + run.End.Signal
		}
		if run.End.ExitStatus != nil {
			out += fmt.Sprintf(", the machine says status %d", *run.End.ExitStatus)
		}
	}
	if run.Failure != nil {
		out += fmt.Sprintf(" (%s: %s)", run.Failure.Code, run.Failure.Message)
	}
	return out
}

// quiet is how long the output may be silent after the end of the run before nobody waits for the rest. again is the pause
// before the stream is asked for once more, and soon the one while the run gets ready. For tests they are shorter.
var (
	quiet = 10 * time.Second
	again = 2 * time.Second
	soon  = 250 * time.Millisecond
)

// tail follows the output until it is whole or the run has ended. A run that was cut off, or a keeper that is not ready
// yet, ends the stream before the program does, so it is asked for again and goes on where it was.
//
// It asks before the program has started, because the place keeps no output: what a quick program wrote is gone when its
// `running` is seen. Until ran says that the program started, the pause is short, and next cuts it.
func tail(ctx context.Context, stream *client.Stream, ran func() bool, next, over <-chan struct{}) error {
	for {
		last := false
		select {
		case <-over:
			last = true
		default:
		}
		follow, pause := stream.Follow, again
		if !ran() {
			follow, pause = stream.Attach, soon
		}
		err := follow(ctx)
		if err == nil || last || ctx.Err() != nil || client.Final(err) {
			return err
		}
		// A keeper that shows nothing before the start says so, and asking more often would not change it.
		var no *client.Error
		if errors.As(err, &no) && (no.Code == "wrong_state" || no.Code == "rate_limited") {
			pause = again
		}
		select {
		case <-over:
		case <-ctx.Done():
			return err
		case <-next:
		case <-time.After(pause):
		}
	}
}

// endingWait is how long follow waits for the end of a run that is ending: as long as its keeper may take, which is what
// collecting the result and writing the records need. endingNote is when it says that it waits.
const (
	endingWait = contract.KeeperGrace
	endingNote = 5 * time.Second
)

// after calls then when d has passed, unless it is stopped before. A test has its own.
var after = func(d time.Duration, then func()) (stop func()) {
	t := time.AfterFunc(d, then)
	return func() { t.Stop() }
}

// follow shows the states and the output until the run has ended.
func (c *command) follow(ctx context.Context, id string) (int, error) {
	outer := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stream := c.NewStream(id, client.Output{Stdout: c.screen.program("output"), Stderr: c.screen.program("error_output"),
		Gap: func(bytes uint64) { c.incomplete(id, fmt.Sprintf("%d bytes are no longer there", bytes)) }})
	var output chan error
	over, next := make(chan struct{}), make(chan struct{}, 1)
	var ran atomic.Bool // the program has started
	var stopNote, stopLate func()
	state, err := c.States(ctx, id, func(state string) bool {
		if state == "ending" && stopLate == nil {
			stopNote = after(endingNote, func() { c.screen.say("The run is ending; its result is being collected.") })
			stopLate = after(endingWait, cancel)
		}
		if c.json {
			c.screen.object(map[string]string{"event": "state", "run_id": id, "state": state})
		} else {
			c.screen.say("run %s is %s", id, state)
		}
		// A quick program can be over before its `running` was seen.
		if state == "running" || state == "cut_off" || state == "ending" || state == "completed" {
			ran.Store(true)
			select {
			case next <- struct{}{}:
			default:
			}
		}
		if output == nil && state != "failed" && state != "interrupted" {
			output = make(chan error, 1)
			go func() { output <- tail(ctx, stream, ran.Load, next, over) }()
		}
		return false
	})
	close(over)
	if stopLate != nil {
		stopNote()
		stopLate()
	}
	if err != nil {
		cancel()
	}
	whole, gone := stream.Whole(), false
	switch {
	case output == nil:
	case !ran.Load(): // no program, so there is nothing to wait for
		cancel()
		<-output
	default:
		shown := wait(output, stream, cancel)
		var no *client.Error
		gone = errors.As(shown, &no) && no.Code == "wrong_state" // the program is over, so its keeper shows nothing more
		if whole = shown == nil && stream.Whole(); shown != nil && !gone && err == nil && outer.Err() == nil {
			c.incomplete(id, shown.Error())
		}
	}
	if err != nil {
		return exitUnavailable, fmt.Errorf("the run was %s when it was last seen: %w", orNothing(state), err)
	}
	run, err := c.Get(outer, id)
	if err != nil {
		return exitUnavailable, err
	}
	if c.json {
		c.screen.answer("%s", oneLine(run.Raw))
	} else {
		c.screen.say("run %s is %s%s", id, run.State, ending(run))
	}
	if gone {
		const why = "The output of this run is not kept on the cluster; its record and files are."
		c.screen.say("%s", why)
		if c.json {
			c.screen.object(map[string]string{"event": "incomplete", "run_id": id, "why": why})
		}
	}
	// Output that is gone for this reason does not change what the program ended with.
	if status, is := programStatus(run); is && (whole || gone) {
		return status, nil
	}
	return exitFailed, nil
}

// signals are the numbers on Linux, where the program runs.
var signals = map[string]int{"SIGHUP": 1, "SIGINT": 2, "SIGQUIT": 3, "SIGILL": 4, "SIGTRAP": 5, "SIGABRT": 6, "SIGBUS": 7,
	"SIGFPE": 8, "SIGKILL": 9, "SIGUSR1": 10, "SIGSEGV": 11, "SIGUSR2": 12, "SIGPIPE": 13, "SIGALRM": 14, "SIGTERM": 15,
	"SIGXCPU": 24, "SIGXFSZ": 25, "SIGSYS": 31}

// programStatus is what a shell would say of the program: its exit status, or 128 and the number of the signal that ended
// it. It says nothing when the place, and not the program or a person, ended the run.
func programStatus(run client.Run) (int, bool) {
	end := run.End
	if end == nil || !(run.State == "completed" || end.Reason == "stopped") {
		return 0, false
	}
	if n, known := signals[end.Signal]; known {
		return 128 + n, true
	}
	if end.Signal == "" && end.ExitStatus != nil && *end.ExitStatus >= 0 && *end.ExitStatus <= 255 {
		return *end.ExitStatus, true
	}
	return 0, false
}

func orNothing(state string) string {
	if state == "" {
		return "in no state"
	}
	return state
}

// wait gives the end of the output. It gives up when no byte came for some time, not when much is left.
func wait(output <-chan error, stream *client.Stream, cancel func()) error {
	since := time.Now()
	look := time.NewTicker(quiet / 10)
	defer look.Stop()
	for {
		select {
		case err := <-output:
			return err
		case <-look.C:
			if last := stream.Last(); last.After(since) {
				since = last
			}
			if time.Since(since) > quiet {
				cancel()
				if err := <-output; err != nil {
					return fmt.Errorf("nothing came for %s: %w", quiet, err)
				}
				return nil
			}
		}
	}
}

// incomplete says that somebody who reads the output does not have all of it.
func (c *command) incomplete(id, why string) {
	c.screen.say("the output is not whole: %s", why)
	if c.json {
		c.screen.object(map[string]string{"event": "incomplete", "run_id": id, "why": why})
	}
}

var partFiles = map[string]string{"patch": "changes.patch", "changes": "changes.tar.gz", "outputs": "outputs.tar.gz"}

func (c *command) result(ctx context.Context, id string) (int, error) {
	r, err := c.Result(ctx, id)
	if err != nil {
		return exitUnavailable, err
	}
	if c.json {
		c.screen.answer("%s", oneLine(r.Raw))
	} else {
		c.screen.answer("%s", "Result of "+id+". The run says all of this; Aviary only carried it.")
		if !r.Complete {
			c.screen.answer("  not whole: the run lives, or its end could not be collected")
		}
		for _, part := range r.Parts {
			c.screen.answer("  part %s, %d bytes, %s", record.Show(part.Part), part.Bytes, record.Show(part.Digest))
			if part.Checkpoint != "" {
				c.screen.answer("    a checkpoint of %s, not the end: the machine was lost, and the work after it is gone", record.Show(part.Checkpoint))
			}
		}
		for _, text := range []struct{ name, text string }{{"last message", r.LastMessage}, {"error output", r.ErrorOutput}} {
			if text.text != "" {
				c.screen.answer("  %s:\n%s", text.name, c.screen.quoted(text.text))
			}
		}
	}
	code := exitGood
	if !r.Complete {
		code = exitFailed
	}
	for _, part := range r.Parts {
		if partFiles[part.Part] == "" {
			c.screen.say("this client does not know the part %s and left it out", record.Quote(part.Part))
			code = exitFailed
		}
	}
	if c.to == "" {
		return code, nil
	}
	if err := os.MkdirAll(c.to, 0o700); err != nil {
		return exitFailed, err
	}
	for _, part := range r.Parts {
		name, known := partFiles[part.Part]
		if !known {
			continue
		}
		path := filepath.Join(c.to, name)
		if err := c.FetchPart(ctx, id, part, path); err != nil {
			return exitFailed, err
		}
		c.screen.say("wrote %s", path)
	}
	return code, nil
}

func (c *command) verify(ctx context.Context, id string) (int, error) {
	data, err := c.Export(ctx, id, c.force)
	if err != nil {
		return exitUnavailable, err
	}
	if c.to != "" {
		if err := client.NewFile(c.to, data); err != nil {
			return exitFailed, err
		}
		c.screen.say("wrote %s", c.to)
	}
	verdict, good, err := c.Verify(data, id)
	if err != nil {
		return exitFailed, err
	}
	var faults, warnings []string
	for _, f := range verdict.Faults {
		faults = append(faults, string(f.Kind))
	}
	for _, f := range verdict.Warnings {
		warnings = append(warnings, string(f.Kind))
	}
	if c.json {
		c.screen.object(map[string]any{"run_id": id, "good": good, "records": verdict.Records, "sealed_through": verdict.SealedThrough,
			"faults": append([]string{}, faults...), "warnings": append([]string{}, warnings...), "lost": verdict.Losses, "deleted": verdict.Deleted, "fail_closed_off": verdict.FailClosedOff,
			"closed_by_core": verdict.ClosedByCore})
	} else {
		for _, f := range faults {
			c.screen.answer("  fault: %s", record.Show(f))
		}
		for _, w := range warnings {
			c.screen.answer("  warning: %s", record.Show(w))
		}
		for what, n := range verdict.Losses {
			c.screen.answer("  lost: %s x %d", record.Quote(what), n)
		}
		if verdict.FailClosedOff {
			c.screen.answer("  warning: the run was set to go on without a log (failClosed: false), so things may be missing that no record names")
		}
		if verdict.ClosedByCore {
			c.screen.answer("%s", "  note: the core wrote the end of this run on the word of the cluster. No keeper of the run wrote it.")
		}
		switch {
		case !good && len(faults) == 0:
			c.screen.answer("%s", "The log of "+id+" is NOT proven: it is of another run, or the keys are not exactly those of the pinned core.")
		case !good:
			c.screen.answer("%s", "The log of "+id+" is NOT good.")
		case verdict.Deleted:
			c.screen.answer("%s", "The log of "+id+" was deleted, and the core signed that. Nobody can say any more what was in it.")
		default:
			c.screen.answer("The log of %s is good: %d records, signed by the pinned core.", id, verdict.Records)
		}
	}
	switch {
	case !good:
		return exitFailed, nil
	case verdict.Deleted:
		return exitDeleted, nil
	}
	return exitGood, nil
}

// oneLine gives an answer of the place as one line of JSON without a character that controls a terminal.
func oneLine(raw json.RawMessage) []byte {
	text, err := json.Marshal(raw)
	if err != nil {
		return []byte("null")
	}
	return client.CleanJSON(text)
}
