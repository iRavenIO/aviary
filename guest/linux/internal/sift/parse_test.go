package sift

import (
	"fmt"
	"math/rand"
	"reflect"
	"strings"
	"testing"
)

func TestParse(t *testing.T) {
	cases := []struct {
		command string
		program Program
		args    Args
	}{
		{"go test ./...", "go", Args{"test", "./..."}},
		{"  ls   -la  /tmp ", "ls", Args{"-la", "/tmp"}},
		{"/usr/bin/git status", "git", Args{"status"}},
		{"FOO=1 BAR='a b' make all", "make", Args{"all"}},
		{`echo "a b" 'c d' e\ f`, "echo", Args{"a b", "c d", "e f"}},
		{`echo "say \"hi\" \$HOME"`, "echo", Args{`say "hi" $HOME`}},
		{`echo ''`, "echo", Args{""}},
		{"sudo -u deploy make", "make", Args{}},
		{"sudo -E -u deploy -g staff make test", "make", Args{"test"}},
		{"nice -n 5 make", "make", Args{}},
		{"nice make", "make", Args{}},
		{"env -i PATH=/bin make", "make", Args{}},
		{"env -u HOME FOO=1 make", "make", Args{}},
		{"time -p make", "make", Args{}},
		{"time make", "make", Args{}},
		{"npx -y prettier --check .", "prettier", Args{"--check", "."}},
		{"pnpm exec vitest run", "vitest", Args{"run"}},
		{"yarn jest --ci", "jest", Args{"--ci"}},
		{"yarn run jest", "jest", Args{}},
		{"uv run pytest -q", "pytest", Args{"-q"}},
		{"uv run --frozen --with rich pytest", "pytest", Args{}},
		{"python -m pytest -x", "pytest", Args{"-x"}},
		{"python3.12 -m unittest", "unittest", Args{}},
		{"bundle exec rspec", "rspec", Args{}},
		{"sudo nice -n 3 env FOO=1 uv run pytest", "pytest", Args{}},
		{"cmd 2>&1", "cmd", Args{}},
		{"cmd 1>&2 arg", "cmd", Args{"arg"}},
		{"cmd 2>&1 arg", "cmd", Args{"arg"}},
		{"echo a&b", "", nil},
	}
	for _, c := range cases {
		p, a, ok := Parse(c.command)
		if c.program == "" {
			if ok {
				t.Errorf("Parse(%q) matched %q", c.command, p)
			}
			continue
		}
		sameArgs := reflect.DeepEqual(a, c.args) || len(a) == 0 && len(c.args) == 0
		if !ok || p != c.program || !sameArgs {
			t.Errorf("Parse(%q) = %q %q %v; want %q %q", c.command, p, a, ok, c.program, c.args)
		}
	}
}

func TestEveryCompoundFormMatchesNothing(t *testing.T) {
	for _, command := range []string{
		"a && b", "a || b", "a; b", "a ;b", "a | b", "a |& b", "a & b", "a &", "a\nb", "a\r\nb",
		"(a)", "(a; b)", "{ a; }", "{ a ; }", "a )", "cat <<EOF", "cat <<-EOF", "cat <<< word",
		"echo $(date)", "echo `date`", `echo "$(date)"`, "echo \"`date`\"", "diff <(a) <(b)",
		"tee >(cat)", "a > out", "a >> out", "a < in", "a 2> err", "a &> all", "a &>> all",
		"a >out", "a 2>/dev/null", "a > /dev/null 2>&1", "echo 'unclosed", `echo "unclosed`,
		"FOO=1 a && b", "sudo a | b", "",
	} {
		if p, a, ok := Parse(command); ok {
			t.Errorf("Parse(%q) matched %q %q", command, p, a)
		}
	}
	// Quoted operators are plain characters.
	for _, command := range []string{`echo "a && b"`, `echo 'a | b'`, `echo "a > b"`, `echo a\;b`, `echo '$(x)'`} {
		if _, _, ok := Parse(command); !ok {
			t.Errorf("Parse(%q) did not match", command)
		}
	}
}

func TestRedirects(t *testing.T) {
	for command, want := range map[string]bool{
		"a > out": true, "a >> out": true, "a < in": true, "a 2>err": true, "a &> all": true,
		"a 2>&1": false, "a 1>&2": false, "a": false, `echo ">"`: false, "a 2>&1 > out": true,
		"cat <<EOF": true,
	} {
		if got := Redirects(command); got != want {
			t.Errorf("Redirects(%q) = %v", command, got)
		}
	}
}

func TestDisabled(t *testing.T) {
	for command, want := range map[string]bool{
		"AVIARY_SIFT=0 make": true, "FOO=1 AVIARY_SIFT=0 make": true, "AVIARY_SIFT=0 a && b": true,
		"AVIARY_SIFT=1 make": false, "make AVIARY_SIFT=0": false, "make": false, "": false,
		"echo AVIARY_SIFT=0": false, "AVIARY_SIFT=00 make": false,
		"cd x && AVIARY_SIFT=0 make": true, "make | AVIARY_SIFT=0 tee log": true, "cd x && make AVIARY_SIFT=0": false,
	} {
		if got := Disabled(command); got != want {
			t.Errorf("Disabled(%q) = %v", command, got)
		}
	}
}

func TestCapOnly(t *testing.T) {
	for command, want := range map[string]bool{
		"cat a.txt": true, "head -n 5 f": true, "tail -f log": true, "less x": true,
		"sed -n 1,5p f": true, "sed -nE /x/p f": true, "sed s/a/b/ f": false,
		"git diff": true, "git show HEAD": true, "git -C /w diff --stat": true,
		"git --no-pager show": true, "git status": false, "git log": false,
		"aviary-sift recall 3": true, "aviary-sift stats": false, "sudo cat f": true,
		"cat f | grep x": true, "cd x && cat f": true, "make; git diff": true, "make | tee log": false,
		"(cd x; sed -n 1p f)": true, "ls": false, "": false, "echo cat": false,
	} {
		if got := CapOnly(command); got != want {
			t.Errorf("CapOnly(%q) = %v", command, got)
		}
	}
}

func FuzzParse(f *testing.F) {
	for _, s := range []string{"", "a b", "a && b", "'", `"`, "a\\", "$(", "`", "2>&1", ">&", "a 2>&", "<<", "{ }"} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, s string) {
		p, a, ok := Parse(s)
		if !ok && (p != "" || a != nil) {
			t.Fatalf("not ok but a result for %q", s)
		}
		Redirects(s)
		Disabled(s)
		CapOnly(s)
	})
}

func TestParseOnRandomText(t *testing.T) {
	r := rand.New(rand.NewSource(3))
	pieces := []string{"a", " ", "'", `"`, "\\", "$(", ")", "`", "&&", "|", ";", ">", "<", "2>&1", "\n", "sudo ", "FOO=1 ", "{", "}"}
	for i := 0; i < 5000; i++ {
		var b strings.Builder
		for n := r.Intn(12); n > 0; n-- {
			b.WriteString(pieces[r.Intn(len(pieces))])
		}
		Parse(b.String())
		Redirects(b.String())
		Disabled(b.String())
		CapOnly(b.String())
	}
}

func TestAfterCDLeavesOnlyAPlainFolderOut(t *testing.T) {
	for command, want := range map[string]string{
		"cd /tmp/x && go test ./...": " go test ./...",
		"  cd ../a-b&&go test":       "go test",
		`cd "/tmp/my dir" && make`:   " make",
		"cd 'my dir' && make":        " make",
		"cd a && cd b && make":       " cd b && make",
		"cd - && make":               "cd - && make",
		"cd && make":                 "cd && make",
		"cd a b && make":             "cd a b && make",
		"cd a; make":                 "cd a; make",
		"cd a || make":               "cd a || make",
		"cd a & make":                "cd a & make",
		"cd a | make && b":           "cd a | make && b",
		"cd $(x) && make":            "cd $(x) && make",
		"cd $HOME && make":           "cd $HOME && make",
		`cd "$X" && make`:            `cd "$X" && make`,
		"cd `x` && make":             "cd `x` && make",
		"cd a > f && make":           "cd a > f && make",
		"cd a\nmake && b":            "cd a\nmake && b",
		"cdx a && make":              "cdx a && make",
		"echo cd a && make":          "echo cd a && make",
	} {
		if got := afterCD(command); got != want {
			t.Errorf("%q: got %q, want %q", command, got, want)
		}
	}
}

func TestRuleMatchesAfterALeadingCD(t *testing.T) {
	var b strings.Builder
	for i := range 100 {
		fmt.Fprintf(&b, "=== RUN   Test%d\n--- PASS: Test%d (0.00s)\n", i, i)
	}
	b.WriteString("PASS\nok  \tgop\t0.005s\n")
	plain := smart(t, "go test -v ./...", b.String(), "")
	if plain.Rule == "" {
		t.Fatal("the plain command matches no rule")
	}
	if got := smart(t, "cd /tmp/gop && go test -v ./...", b.String(), ""); got.Rule != plain.Rule || got.Stdout != plain.Stdout {
		t.Errorf("rule %q, want %q", got.Rule, plain.Rule)
	}
	for _, command := range []string{
		"cd a && go test -v ./... | tail", "cd a && go test -v ./... && make", "cd a; go test -v ./...",
		"cd a && go test -v -json ./...",
	} {
		if got := smart(t, command, b.String(), ""); got.Rule != "" {
			t.Errorf("%q: rule %q", command, got.Rule)
		}
	}
	// The error of a cd that fails is kept.
	failed := "bash: line 1: cd: a: No such file or directory\n"
	if got := smart(t, "cd a && go test -v ./...", "", failed); got.Stderr != failed {
		t.Errorf("stderr %q", got.Stderr)
	}
	if got, ok := Rewrite("cd a && go test -v ./..."); ok {
		t.Errorf("rewritten to %q", got)
	}
}
