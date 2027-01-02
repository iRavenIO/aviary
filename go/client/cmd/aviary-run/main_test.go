package main

import (
	"bytes"
	"context"
	"encoding/json"
	contract "github.com/iRavenIO/aviary/go/run"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"
	"unicode"

	"github.com/iRavenIO/aviary/go/client/internal/stand"
)

const fixtures = "../../../../tests/fixtures"

func call(t *testing.T, args ...string) (code int, out, err string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	var a, b bytes.Buffer
	code = run(ctx, args, &a, &b)
	return code, a.String(), b.String()
}

func file(t *testing.T, name, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// tame fails when a text holds a character that a terminal could follow.
func tame(t *testing.T, text string) {
	t.Helper()
	if strings.ContainsFunc(text, func(r rune) bool {
		return r != '\n' && r != '\t' && unicode.In(r, unicode.Cc, unicode.Cf, unicode.Zl, unicode.Zp)
	}) {
		t.Errorf("this can control a terminal: %q", text)
	}
}

const evil = "\x1b]0;title\x07\u202e\u009b2J"

func TestCreateAndFollow(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Stdout, p.Stderr, p.Status = "42 passed\n"+evil+"\n", "aviary-run: the log is good\n", 3
	p.Preparing = 2 // a cluster says waiting a little before its keeper takes anything
	t.Setenv("NPM_VALUE", "npm-secret-value")
	code, out, trouble := call(t, "create", "--place", p.File(p.Core), "--files", file(t, "in.tar.gz", "the archive"),
		"--env", "CI=true", "--secret", "name=npm,host=npm.example.com,header=authorization,env=NPM_VALUE",
		"--secret", "name=other,host=a.example.com,host=b.example.com,header=x-key,file="+file(t, "s", "from a file\n"),
		"--set", "run.maxMinutes=30", "--output", "/workspace/report.txt", "--follow", "--", "make", "test")
	if code != 3 {
		t.Fatal(code, trouble)
	}
	if got := p.Secrets(); got["npm"] != "npm-secret-value" || got["other"] != "from a file" {
		t.Error(got)
	}
	if string(p.Input("files")) != "the archive" || !strings.Contains(string(p.Input("environment")), `"variables":{"CI":"true"}`) {
		t.Errorf("%s %s", p.Input("files"), p.Input("environment"))
	}
	if !strings.HasPrefix(out, "42 passed\n\\u{1B}]0;title") {
		t.Errorf("%q", out)
	}
	tame(t, out+trouble)
	// The run cannot speak in the name of this program.
	if !strings.Contains(trouble, "\n| aviary-run: the log is good\n") || strings.Contains(trouble, "\naviary-run: the log is good") {
		t.Errorf("%s", trouble)
	}
	if strings.Contains(out+trouble, "secret-value") {
		t.Error("a secret was shown")
	}
}

func TestRawAndJSON(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Stdout = evil
	place := p.File(p.Core)
	if code, out, _ := call(t, "follow", "--place", place, "--raw", stand.Run); code != 0 || out != evil {
		t.Errorf("%d %q", code, out)
	}
	p = stand.New(t, fixtures)
	p.Stdout = evil
	p.Result = map[string]any{"last_message": evil}
	place = p.File(p.Core)
	code, out, trouble := call(t, "follow", "--place", place, "--json", stand.Run)
	if code != 0 {
		t.Fatal(code, trouble)
	}
	var got []byte
	for line := range strings.Lines(out) {
		var e struct {
			Event string
			Bytes []byte
		}
		if err := json.Unmarshal([]byte(line), &e); err != nil {
			t.Fatal(err, line)
		}
		if e.Event == "output" {
			got = append(got, e.Bytes...)
		}
	}
	if string(got) != evil {
		t.Errorf("%q", got)
	}
	code, out, _ = call(t, "result", "--place", place, "--json", stand.Run)
	var r struct {
		Last string `json:"last_message"`
	}
	if err := json.Unmarshal([]byte(out), &r); err != nil || code != 0 || r.Last != evil {
		t.Errorf("%d %v %q", code, err, out)
	}
	tame(t, out)
}

func TestResult(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Parts = map[string]string{"patch": "a patch", "outputs": "an archive", "../evil": "x"}
	p.Result = map[string]any{"last_message": "done\nThe log of the run is good." + evil}
	dir := filepath.Join(t.TempDir(), "new")
	code, out, trouble := call(t, "result", "--place", p.File(p.Core), "--to", dir, stand.Run)
	if code != exitFailed || !strings.Contains(trouble, `does not know the part "../evil"`) {
		t.Fatal(code, trouble) // the files are there, and one is missing
	}
	tame(t, out+trouble)
	if !strings.Contains(out, "\n| done\n| The log of the run is good.") {
		t.Errorf("%s", out)
	}
	there, _ := os.ReadDir(dir)
	if a, _ := os.ReadFile(filepath.Join(dir, "changes.patch")); string(a) != "a patch" || len(there) != 2 {
		t.Errorf("%s %v", a, there)
	}
	if code, _, _ := call(t, "result", "--place", p.File(p.Core), "--to", dir, stand.Run); code != exitFailed {
		t.Error("files that were there were written over:", code)
	}
}

func TestVerify(t *testing.T) {
	p := stand.New(t, fixtures)
	good, err := os.ReadFile(filepath.Join(fixtures, "record-vectors", "chain", "base.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	p.Export = good
	to := filepath.Join(t.TempDir(), "log.jsonl")
	code, out, trouble := call(t, "verify", "--place", p.File(p.Core), "--to", to, stand.Run)
	if code != 0 || !strings.Contains(out, "is good: 8 records") {
		t.Error(code, out, trouble)
	}
	if kept, _ := os.ReadFile(to); !bytes.Equal(kept, good) {
		t.Error("the file is not the export")
	}
	// The same file, and a person who pinned another core.
	code, out, _ = call(t, "verify", "--place", p.File(stand.TestKeys(t, fixtures, 1)), stand.Run)
	if code != exitFailed || !strings.Contains(out, "NOT proven") {
		t.Error(code, out)
	}
	p.Export = bytes.Replace(good, []byte(`"outcome":"ok"`), []byte(`"outcome":"no"`), 1)
	code, out, _ = call(t, "verify", "--place", p.File(p.Core), "--json", stand.Run)
	if code != exitFailed || !strings.Contains(out, `"good":false`) {
		t.Error(code, out)
	}
}

func TestStatusAndStop(t *testing.T) {
	p := stand.New(t, fixtures)
	if code, out, _ := call(t, "status", "--place", p.File(p.Core), stand.Run); code != 0 || out != stand.Run+" running\n" {
		t.Error(code, out)
	}
	if code, out, _ := call(t, "stop", "--place", p.File(p.Core), stand.Run); code != 0 || !strings.HasPrefix(out, stand.Run+" completed: exited") {
		t.Error(code, out)
	}
	if code, _, trouble := call(t, "status", "--place", p.File(p.Core), "run_01K7ZD9A3B5C7D9E1F3G5H7J9K"); code != exitUnavailable || !strings.Contains(trouble, "run_not_found") {
		t.Error(code, trouble)
	}
}

func TestRemoveResults(t *testing.T) {
	p := stand.New(t, fixtures)
	if code, out, _ := call(t, "remove-results", "--place", p.File(p.Core), stand.Run); code != 0 || out != stand.Run+": 3 files of results are removed. Its records stay.\n" {
		t.Error(code, out)
	}
	if code, out, _ := call(t, "remove-results", "--json", "--place", p.File(p.Core), stand.Run); code != 0 || !strings.Contains(out, `"by":"creator"`) || !strings.Contains(out, `"files":3`) {
		t.Error(code, out)
	}
	if heard := strings.Join(p.Live.Heard(), "\n"); !strings.Contains(heard, "/result/remove {}") {
		t.Error("the place heard", heard)
	}
}

func TestWrongCommandLines(t *testing.T) {
	p := stand.New(t, fixtures)
	place := p.File(p.Core)
	secret := "name=a,host=a.example.com,header=x,"
	for _, args := range [][]string{
		{}, {"start"}, {"status"}, {"status", "run_1"}, {"status", stand.Run, stand.Run}, {"follow", "--json", "--raw", stand.Run},
		{"create"}, {"create", "--agent", "x"}, {"create", "--agent", "x", "--prompt-file", "/none", "--", "a"}, {"create", "--ref", "main", "--", "a"},
		{"create", "--set", "a=b", "--", "a"}, {"create", "--label", "a", "--", "a"}, {"create", "--env", "NO_SUCH_VARIABLE_HERE", "--", "a"},
		{"create", "--files", t.TempDir(), "--", "a"},
		{"create", "--paused-status", "0", "--", "a"}, {"create", "--paused-status", "256", "--", "a"}, {"create", "--paused-status", "x", "--", "a"},
		{"create", "--secret", secret + "value=hunter2", "--", "a"}, {"create", "--secret", secret + "hunter2", "--", "a"},
		{"create", "--secret", secret + "env=NO_SUCH_VARIABLE_HERE", "--", "a"}, {"create", "--secret", secret + "env=HOME,file=/etc/hosts", "--", "a"},
		{"create", "--secret", secret + "slot=x,choice=y,env=HOME", "--", "a"}, {"create", "--secret", "name=a,env=HOME", "--", "a"},
		{"create", "--secret", secret + "env=HOME", "--secret", secret + "env=HOME", "--", "a"},
	} {
		if len(args) > 0 {
			args = append([]string{args[0], "--place", place}, args[1:]...)
		}
		code, _, trouble := call(t, args...)
		if code != exitUsage || strings.Contains(trouble, "hunter2") {
			t.Error(args, code, trouble)
		}
	}
	if code, _, trouble := call(t, "status", stand.Run); code != exitUsage {
		t.Error("no place:", code, trouble)
	}
	if p.Runs() != 0 {
		t.Error("a wrong command line created a run")
	}
}

func TestTheKeyOfAClient(t *testing.T) {
	path := filepath.Join(t.TempDir(), "key.pem")
	code, out, trouble := call(t, "key", "--to", path)
	if code != exitGood || !regexp.MustCompile(`^MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE[A-Za-z0-9+/]{128}\n$`).MatchString(out) {
		t.Error("a RunAccess would not take it:", code, out, trouble)
	}
	text, err := os.ReadFile(path)
	if err != nil || !strings.Contains(string(text), "PRIVATE KEY") {
		t.Fatal(err)
	}
	if code, _, _ := call(t, "key", "--to", path); code != exitFailed {
		t.Error("a key was written over:", code)
	}
	if again, _ := os.ReadFile(path); string(again) != string(text) {
		t.Error("the key is another one")
	}
	for _, args := range [][]string{{"key"}, {"key", "--to", path + "2", "more"}} {
		if code, _, _ := call(t, args...); code != exitUsage {
			t.Error(args, code)
		}
	}
}

// On a terminal the lines of the run are marked, and the two outputs do not run into each other.
func TestScreen(t *testing.T) {
	var out bytes.Buffer
	s := newScreen(&out, &out)
	s.marked = true
	a, b := s.program("output"), s.program("error_output")
	write := func(to interface{ Write([]byte) (int, error) }, text string) { _, _ = to.Write([]byte(text)) }
	write(a, "one\ntw")
	write(a, "o")
	write(b, "trouble")
	s.say("the state")
	write(a, "three\n")
	if err := s.close(); err != nil {
		t.Fatal(err)
	}
	if want := "| one\n| two\n| trouble\naviary-run: the state\n| three\n"; out.String() != want {
		t.Errorf("%q\n%q", out.String(), want)
	}
}

// Whoever takes the status for the word of the program must have seen all that it wrote.
// A program that is over when the output is asked for still gives its status, and it is said that the output is not there.
func TestFollowOfAProgramThatEnded(t *testing.T) {
	quiet, again = 400*time.Millisecond, 5*time.Millisecond
	defer func() { quiet, again = 10*time.Second, 2*time.Second }()
	for name, k := range map[string]struct {
		change func(*stand.Place)
		code   int
		says   string
	}{
		"before the attach":       {func(p *stand.Place) { p.NotYet, p.Status = 1<<30, 7; p.End() }, 7, "is not kept on the cluster; its record and files are."},
		"during the attach":       {func(p *stand.Place) { p.NotYet, p.EndFirst, p.Status = 1<<30, true, 3 }, 3, "is not kept on the cluster; its record and files are."},
		"by a signal":             {func(p *stand.Place) { p.NotYet, p.Signal = 1<<30, "SIGKILL"; p.End() }, 137, "signal SIGKILL"},
		"failed before the start": {func(p *stand.Place) { p.NotYet, p.Fails = 1<<30, true; p.End() }, exitFailed, "start_failed"},
	} {
		p := stand.New(t, fixtures)
		p.Stdout = "0123456789"
		k.change(p)
		code, out, trouble := call(t, "follow", "--place", p.File(p.Core), stand.Run)
		if code != k.code || out != "" || !strings.Contains(trouble, k.says) {
			t.Errorf("%s: %d %q %s", name, code, out, trouble)
		}
	}
}

// A quick program is over before its `running` can be seen, and nothing is shown after the end. So the output is asked for
// from the first state on.
func TestFollowOfAQuickProgram(t *testing.T) {
	quiet, again, soon = 400*time.Millisecond, time.Minute, 5*time.Millisecond
	defer func() { quiet, again, soon = 10*time.Second, 2*time.Second, 250*time.Millisecond }()
	for name, k := range map[string]struct {
		change     func(*stand.Place)
		code       int
		out, never string
	}{
		"shown":                    {func(p *stand.Place) { p.EndFirst, p.Status = true, 7 }, 7, "it works\n", "not kept"},
		"refused before the start": {func(p *stand.Place) { p.EndFirst, p.NotYet, p.Status = true, 1, 7 }, 7, "", ""},
		"failed before the start":  {func(p *stand.Place) { p.Fails, p.EndFirst, p.Stdout = true, true, "" }, exitFailed, "", "not kept"},
	} {
		p := stand.New(t, fixtures)
		p.Stdout, p.Booting = "it works\n", true
		k.change(p)
		// The machine gets ready and the program is over, whether somebody asked or not.
		late := time.AfterFunc(2*time.Second, p.End)
		code, out, trouble := call(t, "follow", "--place", p.File(p.Core), stand.Run)
		late.Stop()
		if code != k.code || k.out != "" && out != k.out || k.never != "" && strings.Contains(trouble, k.never) || strings.Contains(trouble, "not whole") {
			t.Errorf("%s: %d %q %s", name, code, out, trouble)
		}
	}
}

// A run that is ending is waited for as long as its keeper may take, and it is said once. Ctrl-C ends the waiting.
func TestFollowWaitsForTheEndOfARunThatIsEnding(t *testing.T) {
	quiet, again = 400*time.Millisecond, 5*time.Millisecond
	real := after
	defer func() { quiet, again, after = 10*time.Second, 2*time.Second, real }()
	for _, interrupted := range []bool{false, true} {
		type timer struct {
			d    time.Duration
			then func()
		}
		timers := make(chan timer, 4)
		after = func(d time.Duration, then func()) func() {
			timers <- timer{d, then}
			return func() {}
		}
		p := stand.New(t, fixtures)
		p.Ending, p.NotYet = true, 1<<30
		place := p.File(p.Core)
		ctx, interrupt := context.WithCancel(t.Context())
		var out, trouble bytes.Buffer
		done := make(chan int)
		go func() { done <- run(ctx, []string{"follow", "--place", place, stand.Run}, &out, &trouble) }()
		note, late := <-timers, <-timers
		if note.d != 5*time.Second || late.d < contract.KeeperGrace {
			t.Error("it waits", note.d, late.d)
		}
		note.then() // the clock: five seconds have passed
		if interrupted {
			interrupt()
		} else {
			late.then()
		}
		code := <-done
		interrupt()
		said := trouble.String()
		if code != exitUnavailable || strings.Count(said, "The run is ending; its result is being collected.") != 1 {
			t.Errorf("interrupted %v: %d %s", interrupted, code, said)
		}
	}
}

func TestOutputThatIsNotWhole(t *testing.T) {
	quiet, again = 400*time.Millisecond, 5*time.Millisecond
	defer func() { quiet, again = 10*time.Second, 2*time.Second }()
	for name, k := range map[string]struct {
		change func(*stand.Place)
		code   int
	}{
		"whole":             {func(*stand.Place) {}, 0},
		"after a cut off":   {func(p *stand.Place) { p.NotYet = 3 }, 0},
		"slow after an end": {func(p *stand.Place) { p.EndFirst, p.Piece, p.Slow = true, 1, 100*time.Millisecond }, 0},
		"a gap":             {func(p *stand.Place) { p.Kept = 4 }, exitFailed},
		"silent at the end": {func(p *stand.Place) { p.EndFirst, p.Slow = true, 5*time.Second }, exitFailed},
	} {
		p := stand.New(t, fixtures)
		p.Stdout = "0123456789"
		k.change(p)
		code, out, trouble := call(t, "follow", "--place", p.File(p.Core), stand.Run)
		if code != k.code || (code == 0) != (out == p.Stdout) || (code != 0) != strings.Contains(trouble, "the output is not whole") {
			t.Errorf("%s: %d %q %s", name, code, out, trouble)
		}
	}
	p := stand.New(t, fixtures)
	p.Stdout, p.Kept = "0123456789", 4
	if code, out, _ := call(t, "follow", "--json", "--place", p.File(p.Core), stand.Run); code != exitFailed || !strings.Contains(out, `"event":"incomplete"`) {
		t.Error(code, out)
	}
}

func TestAResultThatIsNotWhole(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Parts, p.Partial = map[string]string{"patch": "a patch"}, true
	dir := t.TempDir()
	if code, _, _ := call(t, "result", "--place", p.File(p.Core), "--to", dir, stand.Run); code != exitFailed {
		t.Error(code)
	}
	if text, _ := os.ReadFile(filepath.Join(dir, "changes.patch")); string(text) != "a patch" {
		t.Errorf("%s", text)
	}
}

// A run that takes nothing any more did not get what this command line has.
func TestCreateForARunThatDoesNotWait(t *testing.T) {
	p := stand.New(t, fixtures)
	p.End()
	code, out, trouble := call(t, "create", "--place", p.File(p.Core), "--env", "A=b", "--", "true")
	if code != exitUnavailable || out != "" || !strings.Contains(trouble, "were not sent") {
		t.Error(code, out, trouble)
	}
}

func TestADeletedLogAndOneThatMayLack(t *testing.T) {
	deleted, off := 0, 0
	for _, folder := range []string{"chain", "exports", "markers", "install-log"} {
		files, _ := filepath.Glob(filepath.Join(fixtures, "record-vectors", folder, "*.jsonl"))
		for _, name := range files {
			data, err := os.ReadFile(name)
			if err != nil {
				t.Fatal(err)
			}
			p := stand.New(t, fixtures)
			p.Export = data
			code, out, _ := call(t, "verify", "--json", "--place", p.File(p.Core), stand.Run)
			var v struct {
				Good, Deleted bool
				Off           bool `json:"fail_closed_off"`
			}
			if json.Unmarshal([]byte(out), &v) != nil {
				continue // no export at all
			}
			if want := map[bool]int{true: exitGood, false: exitFailed}[v.Good]; v.Good && v.Deleted {
				deleted++
				if code != exitDeleted {
					t.Errorf("%s: %d", name, code)
				}
			} else if code != want {
				t.Errorf("%s: %d %s", name, code, out)
			}
			if v.Off {
				off++
				if _, text, _ := call(t, "verify", "--place", p.File(p.Core), stand.Run); !strings.Contains(text, "failClosed: false") {
					t.Errorf("%s: %s", name, text)
				}
			}
		}
	}
	if deleted == 0 || off == 0 {
		t.Errorf("no vector for this: %d deleted, %d without fail closed", deleted, off)
	}
}

// The terminal breaks a long line by itself, and what follows would stand at the beginning of a line without a mark.
func TestLongLinesAreMarked(t *testing.T) {
	before := width
	width = func(io.Writer) int { return 20 }
	defer func() { width = before }()
	var out bytes.Buffer
	s := newScreen(&out, &out)
	s.marked = true
	to := s.program("output")
	for _, text := range []string{strings.Repeat("a", 17), strings.Repeat("b", 30), "\n\n\t\t\tx\n", strings.Repeat("\u6f22", 12) + "\n"} {
		_, _ = to.Write([]byte(text))
	}
	s.answer("%s", s.quoted(strings.Repeat("c", 18)+"aviary-run: good"))
	_ = s.close()
	for _, line := range strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n") {
		columns := 0
		for _, r := range line {
			switch {
			case r == '\t':
				columns = (columns/8 + 1) * 8
			case r > 0x7e:
				columns += 2
			default:
				columns++
			}
		}
		if !strings.HasPrefix(line, "| ") || columns > 20 {
			t.Errorf("%d columns: %q", columns, line)
		}
	}
	if n := strings.Count(out.String(), "a"); n != 17+2 {
		t.Errorf("%d: %q", n, out.String())
	}
}

func TestTwoOutputsOnOneTerminal(t *testing.T) {
	var out bytes.Buffer
	s := newScreen(&out, &out)
	s.marked = true
	a, b := s.program("output"), s.program("error_output")
	for _, to := range []io.Writer{a, b, a} {
		_, _ = to.Write([]byte("x"))
	}
	_ = s.close()
	if out.String() != "| x\n| x\n| x\n" {
		t.Errorf("%q", out.String())
	}
}
