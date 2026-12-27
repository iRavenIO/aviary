package sift

import (
	"flag"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
)

var update = flag.Bool("update", false, "write the golden files")

// testRules loads rules written as text, one file each.
func testRules(t *testing.T, texts ...string) (ruleSet, error) {
	t.Helper()
	fsys := fstest.MapFS{}
	for i, text := range texts {
		fsys["rules/"+string(rune('a'+i))+".json"] = &fstest.MapFile{Data: []byte(text)}
	}
	return loadRules(fsys, "rules")
}

// dropAll is a rule that drops every line it may drop.
func dropAll(t *testing.T, family, program string, extra string) ruleSet {
	t.Helper()
	set, err := testRules(t, `{"name":"x","family":"`+family+`","match":[{"program":"`+program+`"}],"dropLines":["^"]`+extra+`}`)
	if err != nil {
		t.Fatal(err)
	}
	return set
}

var long = strings.Repeat("an ordinary line of output\n", 100)

func applied(set ruleSet, command, stdout string) (string, bool) {
	p, a, ok := Parse(command)
	if !ok {
		return stdout, false
	}
	out, _, _, _, ok := set.apply(p, a, Input{Command: command}, stdout, "")
	return out, ok
}

func TestLoadBuiltinRules(t *testing.T) {
	set, err := builtin()
	if err != nil {
		t.Fatal(err)
	}
	if set["pytest"] == nil {
		t.Fatal("no pytest rule")
	}
}

func TestLoadRefuses(t *testing.T) {
	good := `{"name":"x","family":"tests","match":[{"program":"go","sub":"test"}],"dropLines":["a"]}`
	if _, err := testRules(t, good); err != nil {
		t.Fatal(err)
	}
	bad := map[string][]string{
		"unknown key":       {strings.Replace(good, `"name"`, `"colour":1,"name"`, 1)},
		"unknown operation": {strings.Replace(good, `"dropLines"`, `"dropColumns"`, 1)},
		"unknown block key": {strings.Replace(good, `"dropLines":["a"]`, `"keepBlocks":[{"from":"a"}]`, 1)},
		"bad pattern":       {strings.Replace(good, `["a"]`, `["("]`, 1)},
		"lookahead":         {strings.Replace(good, `["a"]`, `["(?=a)"]`, 1)},
		"empty pattern":     {strings.Replace(good, `["a"]`, `[""]`, 1)},
		"no end of a block": {strings.Replace(good, `"dropLines":["a"]`, `"keepBlocks":[{"start":"a"}]`, 1)},
		"no operation":      {strings.Replace(good, `,"dropLines":["a"]`, ``, 1)},
		"unknown family":    {strings.Replace(good, `"tests"`, `"other"`, 1)},
		"text after":        {good + `{}`},
		"duplicate":         {good, good},
		"program and sub":   {good, strings.Replace(good, `,"sub":"test"`, ``, 1)},
	}
	for name, texts := range bad {
		if set, err := testRules(t, texts...); err == nil || set != nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestGuardErrorLines(t *testing.T) {
	for family, line := range map[string]string{
		"tests": "E   KeyError: 'price'",
		"build": "main.go:3:2: undefined: x",
		"git":   " ! [rejected] main -> main",
		"files": "find: '/root': Permission denied",
	} {
		out, ok := applied(dropAll(t, family, "prog", ""), "prog", long+line+"\n"+long)
		if want := "[... 100 lines left out]\n" + line + "\n[... 100 lines left out]\n"; !ok || out != want {
			t.Errorf("%s: %v %q", family, ok, out)
		}
	}
}

func TestGuardMachineOutput(t *testing.T) {
	set := dropAll(t, "tests", "prog", `,"off":["--json","--porcelain","-z","--format","-o","--reporter"]`)
	if _, ok := applied(set, "prog -v", long); !ok {
		t.Fatal("the rule does not work at all")
	}
	for _, args := range []string{"--json", "--porcelain=v2", "--porc", "-z", "--format=%H", "--format x", "-o json", "-o=json", "--reporter=dot"} {
		if _, ok := applied(set, "prog "+args, long); ok {
			t.Errorf("%s: not switched off", args)
		}
	}
	builtinSet, _ := builtin()
	text := strings.Repeat("tests/test_a.py ........  [ 50%]\n", 40) + "=== 100 passed in 0.10s ===\n"
	if _, ok := applied(builtinSet, "pytest -q -x", text); !ok {
		t.Fatal("pytest -q -x has no rule")
	}
	for _, args := range []string{"-s", "-vs", "-rA", "--capture=no", "--collect-only", "--junitxml=/dev/stdout", "--json-report", "--durations=5"} {
		if _, ok := applied(builtinSet, "pytest "+args, text); ok {
			t.Errorf("pytest %s: not switched off", args)
		}
	}
}

func TestGuardRefusedForms(t *testing.T) {
	refusedForms := map[string][]string{
		"find": {". -delete", ". -exec rm x +", ". -execdir ls x +", ". -ok rm x +", ". -okdir rm x +",
			". -fprint f", ". -fprint0 f", ". -fprintf f %p", ". -fls f"},
		"rg":  {"--pre ./x pat", "--pre=./x pat"},
		"git": {"-c core.pager=x log", "-ccore.pager=x log", "--exec-path=/tmp log", "--config-env=a=B log"},
	}
	for program, forms := range refusedForms {
		set := dropAll(t, "files", program, "")
		if _, ok := applied(set, program+" x", long); !ok {
			t.Fatalf("%s: the rule does not work at all", program)
		}
		for _, args := range forms {
			if _, ok := applied(set, program+" "+args, long); ok {
				t.Errorf("%s %s: matched", program, args)
			}
		}
	}
}

func TestGuardEarnsItsPlace(t *testing.T) {
	// One line of n bytes is left out of a text of size bytes.
	try := func(size, n int) bool {
		set, err := testRules(t, `{"name":"x","family":"tests","match":[{"program":"prog"}],"dropLines":["^d"]}`)
		if err != nil {
			t.Fatal(err)
		}
		_, ok := applied(set, "prog", strings.Repeat("d", n)+"\n"+strings.Repeat("k", size-n-2)+"\n")
		return ok
	}
	cost := len("[... 1 line left out]") + RecallLineBytes(1) + 1
	if !try(1000, 512+cost) || try(1000, 511+cost) {
		t.Error("the 512 byte limit")
	}
	if !try(10000, 2000+cost) || try(10000, 1999+cost) {
		t.Error("the 20 percent limit")
	}
}

func TestMatch(t *testing.T) {
	set, err := testRules(t, `{"name":"x","family":"git","match":[{"program":"git","sub":"log"}],"dropLines":["^"]}`)
	if err != nil {
		t.Fatal(err)
	}
	for command, want := range map[string]bool{
		"git log": true, "git -C /w --no-pager log -5": true, "A=1 sudo git log 2>&1": true,
		"git status": false, "git -C log status": false, "git log | head": false, "git log > f": false,
	} {
		if _, ok := applied(set, command, long); ok != want {
			t.Errorf("%s: %v", command, ok)
		}
	}
}

func TestOrderAndOperations(t *testing.T) {
	set, err := testRules(t, `{"name":"x","family":"tests","match":[{"program":"prog"}],"keepFirst":1,"keepLast":1,
		"keepLines":["^keep","^both"],"dropLines":["^both"],"keepBlocks":[{"start":"^<","end":"^>>"}]}`)
	if err != nil {
		t.Fatal(err)
	}
	r := set["prog"]
	got, left := r.filter("first\na\nkeep 1\nboth\n<\nboth\n>>\nb\nc\nlast")
	want := "first\n[... 1 line left out]\nkeep 1\n[... 1 line left out]\n<\nboth\n>>\n[... 2 lines left out]\nlast"
	if got != want || left != 4 {
		t.Errorf("%d %q", left, got)
	}
}

func TestUnknownShapeIsLeftAlone(t *testing.T) {
	set, _ := builtin()
	// A run that was killed has no summary.
	text := "collected 200 items\n" + strings.Repeat("tests/test_a.py::test_x PASSED\n", 100)
	if out, ok := applied(set, "pytest -v", text); ok || out != text {
		t.Error("a text without a summary was cut")
	}
}

// fixture is one real run.
type fixture struct{ program, name, command, stdout, stderr, dir string }

func fixtures(t *testing.T) (all []fixture) {
	t.Helper()
	dirs, _ := filepath.Glob("testdata/*/*/command")
	for _, c := range dirs {
		dir := filepath.Dir(c)
		read := func(name string) string {
			data, err := os.ReadFile(filepath.Join(dir, name))
			if err != nil {
				t.Fatal(err)
			}
			return string(data)
		}
		all = append(all, fixture{filepath.Base(filepath.Dir(dir)), filepath.Base(dir),
			strings.TrimSpace(read("command")), read("stdout"), read("stderr"), dir})
	}
	if len(all) == 0 {
		t.Fatal("no fixtures")
	}
	return all
}

func smart(t *testing.T, command, stdout, stderr string) Result {
	t.Helper()
	old := rules
	t.Cleanup(func() { rules = old })
	SetRules(builtinRules)
	return Sift(Input{Command: command, Stdout: stdout, Stderr: stderr}, Smart)
}

func TestFixtureGolden(t *testing.T) {
	for _, f := range fixtures(t) {
		res := smart(t, f.command, f.stdout, f.stderr)
		got := res.Stdout
		if res.Stderr != "" {
			got += "--- stderr ---\n" + res.Stderr
		}
		golden(t, f, "want", got)
		if f.stdout != "" && f.stderr != "" {
			one := smart(t, f.command, f.stdout+f.stderr, "")
			golden(t, f, "want-one", one.Stdout)
		}
		percent := 100 * (res.BytesIn - res.BytesOut) / max(res.BytesIn, 1)
		t.Logf("%s | %s | %d | %d | %d%% | %s", f.program, f.name, res.BytesIn, res.BytesOut, percent, res.Rule)
	}
}

func golden(t *testing.T, f fixture, name, got string) {
	t.Helper()
	path := filepath.Join(f.dir, name)
	if *update {
		if err := os.WriteFile(path, []byte(got), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if want, err := os.ReadFile(path); err != nil || got != string(want) {
		t.Errorf("%s/%s differs from %s (%v)", f.program, f.name, name, err)
	}
}

// No error line of any fixture is lost under any embedded rule, with the two texts apart and as
// one.
func TestFixtureErrorLines(t *testing.T) {
	set, err := builtin()
	if err != nil {
		t.Fatal(err)
	}
	all := fixtures(t)
	for _, r := range set {
		// Side by side: every rule over every fixture is slow under the race detector. A rule of
		// two commands runs twice, under two names.
		t.Run(r.Name, func(t *testing.T) {
			t.Parallel()
			for _, f := range all {
				texts := []string{f.stdout, f.stderr, f.stdout + f.stderr}
				slices.Sort(texts)
				for _, text := range slices.Compact(texts) {
					in, _ := generic(text)
					out, _ := r.filter(in)
					kept := strings.Split(out, "\n")
					for _, line := range strings.Split(in, "\n") {
						if !r.errors.MatchString(line) {
							continue
						}
						i := slices.Index(kept, line)
						if i < 0 {
							t.Fatalf("%s/%s lost %q", f.program, f.name, line)
						}
						kept = kept[i+1:] // and in order
					}
				}
			}
		})
	}
}

// Every line from the first failure heading to the end stays, but for the warnings.
func TestPytestTracesWhole(t *testing.T) {
	for _, f := range fixtures(t) {
		start := strings.Index(f.stdout, "= ERRORS =")
		if start < 0 {
			start = strings.Index(f.stdout, "= FAILURES =")
		}
		if f.program != "pytest" || start < 0 {
			continue
		}
		traces := f.stdout[strings.LastIndexByte(f.stdout[:start], '\n')+1:]
		if i := strings.Index(traces, "= warnings summary ="); i >= 0 {
			traces = traces[:strings.LastIndexByte(traces[:i], '\n')+1]
		}
		if res := smart(t, f.command, f.stdout, ""); !strings.Contains(res.Stdout, traces) {
			t.Errorf("%s: a trace is not whole", f.name)
		}
	}
}

// The rewrites of grep, find and tree lose no text: every path can be built again.
func TestGroupLosesNothing(t *testing.T) {
	set, _ := builtin()
	for _, f := range fixtures(t) {
		r := set[strings.Fields(f.command)[0]]
		if r == nil || (r.Group != groupFile && r.Group != groupFolder) {
			continue
		}
		out, left := r.filter(f.stdout)
		var back []string
		head := ""
		for _, line := range strings.Split(out, "\n") {
			rest, indented := strings.CutPrefix(line, "  ")
			switch {
			case indented && head != "":
				line = head + rest
			case r.Group == groupFile && strings.HasSuffix(line, ":") && !strings.Contains(strings.TrimSuffix(line, ":"), ":"):
				head = line
				continue
			case r.Group == groupFolder && strings.HasSuffix(line, "/"):
				head = line
				continue
			default:
				head = ""
			}
			back = append(back, line)
		}
		if left != 0 || strings.Join(back, "\n") != f.stdout {
			t.Errorf("%s/%s: text was lost", f.program, f.name)
		}
	}
}

func TestTreeAndListing(t *testing.T) {
	set, _ := builtin()
	got, _ := set["tree"].filter("r\n├── a\n│\u00a0\u00a0 └── b\n└── c\n    └── d\n")
	if got != "r\n  a\n    b\n  c\n    d\n" {
		t.Errorf("tree: %q", got)
	}
	listing := "d:\n" + strings.Repeat("name\n", 25) + "\ne:\nx\n"
	got, left := set["ls"].filter(listing)
	if want := "d:\n" + strings.Repeat("name\n", 20) + "[... 5 lines left out]\n\ne:\nx\n"; got != want || left != 5 {
		t.Errorf("ls: %d %q", left, got)
	}
	if _, ok := applied(set, "ls -l js", listing); ok {
		t.Error("ls without -R has a rule")
	}
}

// What was measured and left without a rule.
func TestNoRule(t *testing.T) {
	without := []string{"git-log", "git-status", "git-add", "git-push", "git-fetch", "make", "npm-install", "go-build"}
	seen := map[string]bool{}
	for _, f := range fixtures(t) {
		if slices.Contains(without, f.program) {
			seen[f.program] = true
			if res := smart(t, f.command, f.stdout, f.stderr); res.Rule != "" {
				t.Errorf("%s/%s: rule %s", f.program, f.name, res.Rule)
			}
		}
	}
	if len(seen) != len(without) {
		t.Errorf("fixtures of %d programs", len(seen))
	}
}

func TestPassedBlocks(t *testing.T) {
	set, _ := builtin()
	r := set["go test"]
	const tail = "ok  \tx\t0.1s\n"
	run := func(name, body, result string) string { return "=== RUN   " + name + "\n" + body + result }
	pass := run("TestA", "    a_test.go:1: a log\n", "--- PASS: TestA (0.00s)\n")
	if got, _ := r.filter(pass + pass + tail); got != "[... 6 lines left out]\n"+tail {
		t.Errorf("passing: %q", got)
	}
	kept := map[string]string{
		"failed":      run("TestB", "    b_test.go:1: the message\n", "--- FAIL: TestB (0.00s)\n"),
		"skipped":     run("TestB", "    b_test.go:1: the message\n", "--- SKIP: TestB (0.00s)\n"),
		"skipped sub": run("TestB", "    b_test.go:1: the message\n", "--- PASS: TestB (0.00s)\n    --- SKIP: TestB/s (0.00s)\n"),
		"panic":       run("TestB", "    b_test.go:1: the message\npanic: boom\n", "--- PASS: TestB (0.00s)\n"),
		"race":        run("TestB", "    b_test.go:1: the message\nWARNING: DATA RACE\n", "--- PASS: TestB (0.00s)\n"),
		"error line":  run("TestB", "    b_test.go:1: the message: parse error: x\n", "--- PASS: TestB (0.00s)\n"),
		"no result":   run("TestB", "    b_test.go:1: the message\n", ""),
		"parallel": "=== RUN   TestB\n=== PAUSE TestB\n=== RUN   TestC\n=== PAUSE TestC\n=== CONT  TestB\n" +
			"    b_test.go:1: the message\n=== CONT  TestC\n--- PASS: TestC (0.00s)\n--- FAIL: TestB (0.00s)\n",
	}
	for name, text := range kept {
		if got, _ := r.filter(pass + text + tail); !strings.Contains(got, "b_test.go:1: the message") {
			t.Errorf("%s: lost: %q", name, got)
		}
	}
}

func TestWrapperOptions(t *testing.T) {
	set, _ := builtin()
	text := strings.Repeat("tests/test_a.py ........  [ 50%]\n", 40) + "=== 100 passed in 0.10s ===\n"
	for command, want := range map[string]bool{
		"npx pytest -q": true, "pnpm exec pytest": true, "uv run pytest -x": true, "A=1 sudo -u x npx pytest": true,
		"pytest -k npx -x": true, "npx -y pytest": false, "npx --package=p pytest": false,
		"pnpm exec --silent pytest": false, "uv run --with x pytest": false, "sudo uv run -q pytest": false,
	} {
		if _, ok := applied(set, command, text); ok != want {
			t.Errorf("%s: %v", command, ok)
		}
	}
}
