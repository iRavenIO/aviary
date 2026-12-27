package sift

// Tests of the second review's findings.

import (
	"strings"
	"testing"
)

func TestColumnMoveAndEraseKeepErrors(t *testing.T) {
	for _, in := range []string{
		"Error: upload failed\x1b[1GAll files were processed now.\n",
		"error: x\x1b[2K\x1b[1G100% done\n",
		"error: x\r\x1b[Jdone\n",
		"error: x\x1b[2Jdone\n",
		"error: x\x1b[1K\n",
	} {
		out, _, _ := genericLost(in)
		if !strings.Contains(strings.ToLower(out), "error:") {
			t.Errorf("%q: the error is gone: %q", in, out)
		}
		if n := strings.Count(strings.ToLower(out), "error:"); n != 1 {
			t.Errorf("%q: %d times", in, n)
		}
	}
	if out, _, _ := genericLost("downloading\r\x1b[Jdone\n"); out != "done\n" {
		t.Errorf("CSI J: %q", out)
	}
}

func TestEraseIsLinear(t *testing.T) {
	const size = 256 << 10
	half := strings.Repeat("a", size/2)
	for name, line := range map[string]string{
		"erase all":        half + strings.Repeat("\x1b[2K", size/8),
		"erase and write":  half + strings.Repeat("\x1b[2Kx", size/10),
		"far writes":       strings.Repeat("\x1b[1Gx\x1b[4096Gx\x1b[2K", size/18),
		"erase from start": half + "\r" + strings.Repeat("x\x1b[1K", size/10),
	} {
		_, _, _, steps := cleanSteps(line, func(string) {})
		if most := cleanBudget(len(line)) + max(len(line), maxColumn); steps > most {
			t.Errorf("%s: %d steps for %d bytes, over %d", name, steps, len(line), most)
		}
	}
}

func TestPytestKeepsUnknownSections(t *testing.T) {
	set, _ := builtin()
	head := "============================= test session starts ==============================\nplatform linux\n"
	dots := strings.Repeat("tests/test_a.py .........................                    [ 50%]\n", 20)
	rest := "\n---------- coverage: platform linux ----------\nName    Stmts   Miss\nmod.py     10      2\n" +
		"============================= slowest 5 durations ==============================\n0.10s call t\n" +
		"=============================== warnings summary ===============================\nold call\nPASSED  [ 1%]\n" +
		"============================== 500 passed in 1.00s ==============================\n"
	got, ok := applied(set, "pytest", head+dots+rest)
	if !ok || got != "[... 22 lines left out]\n"+rest {
		t.Errorf("%v %q", ok, got)
	}
}

func TestGoTestRunKeepsLogs(t *testing.T) {
	set, _ := builtin()
	block := "=== RUN   TestA\n    a_test.go:1: a log\n--- PASS: TestA (0.00s)\n"
	text := strings.Repeat(block, 100) + "ok  \tx\t0.1s\n"
	got, _ := applied(set, "go test -v ./...", text)
	if strings.Contains(got, "a log") {
		t.Error("without -run the logs of passing tests stay")
	}
	// Under -run the logs stay, and their names. The passing lines alone still go.
	for _, command := range []string{"go test -v -run TestA ./...", "go test -run=TestA -v"} {
		got, ok := applied(set, command, text)
		if strings.Count(got, "a log") != 100 || strings.Count(got, "=== RUN") != 100 {
			t.Errorf("%s: %v logs or names lost", command, ok)
		}
	}
	failed := "=== RUN   TestB\n    b_test.go:1: the message\n--- FAIL: TestB (0.00s)\n"
	got, _ = applied(set, "go test -v", strings.Repeat(block, 100)+failed+"FAIL\n")
	if !strings.Contains(got, "=== RUN   TestB\n    b_test.go:1: the message\n") {
		t.Errorf("a kept block lost its name: %q", got)
	}
}

func TestReadsBehindWords(t *testing.T) {
	for _, command := range []string{
		"for f in a b; do cat $f; done", "while read l; do head x; done", "if cat x; then ls; fi",
		"if true; then cat x; else ls; fi", "{ cat x; }", "( cat x )", "timeout 5 cat x",
		"timeout -s KILL 5 cat x", "xargs -n 1 cat", "find . -exec cat {} +", "nice -n 5 cat x",
		"time cat x", "command cat x", "sudo -u a timeout 5 cat x", "ls | xargs -I {} head {}",
		"nl x", "awk '{print}' x", "bat x", "less x", "more x", "od x", "xxd x", "hexdump x",
		"strings x", "jq . x", "yq . x", "base64 x", "diff a b",
	} {
		if !CapOnly(command) {
			t.Errorf("%q is not a read", command)
		}
	}
	for _, command := range []string{"for f in a; do ls; done", "timeout 5 go test", "find . -exec ls {} +", "xargs rm"} {
		if CapOnly(command) {
			t.Errorf("%q is a read", command)
		}
	}
}

func TestLosslessRewriteCountsItsNotice(t *testing.T) {
	line := RecallLine(0, "abcdefgh")
	if strings.Contains(line, "0 lines") || !strings.Contains(line, "aviary-sift recall abcdefgh") {
		t.Errorf("%q", line)
	}
	if earns(1000, 1000-512-len(line), 0) || !earns(1000, 1000-513-len(line), 0) {
		t.Error("the notice is not counted")
	}
}

func TestGroupOnlyCertainPaths(t *testing.T) {
	set, _ := builtin()
	in := "d/a:b.txt:match\nd/a:b.txt:other\nd/c:x.txt:3:m\nd/c:x.txt:4:m\nd/e:one\nd/e:two\nd/f:3:a: b\nd/f:4:c: d\n"
	got, _ := set["grep"].filter(in)
	want := "d/a:b.txt:match\nd/a:b.txt:other\nd/c:x.txt:3:m\nd/c:x.txt:4:m\nd/e:\n  one\n  two\nd/f:\n  3:a: b\n  4:c: d\n"
	if got != want {
		t.Errorf("%q", got)
	}
}

func TestSmallReviewPoints(t *testing.T) {
	set, _ := builtin()
	if _, ok := applied(set, "git pull --stat", strings.Repeat(" a | 1 +\n", 100)+" 100 files changed\n"); ok {
		t.Error("git pull --stat has a rule")
	}
	got, _ := set["cargo test"].filter("test a ... ignored, needs a network\ntest b ... ignored\ntest c ... ok\ntest result: ok.\n")
	if want := "test a ... ignored, needs a network\n[... 2 lines left out]\ntest result: ok.\n"; got != want {
		t.Errorf("%q", got)
	}
	note := repeatNote + "3 more times]"
	got, _ = set["cargo test"].filter("test c ... ok\n" + note + "\nkept\n" + note + "\ntest result: ok.\n")
	if want := "[... 1 line left out]\nkept\n" + note + "\ntest result: ok.\n"; got != want {
		t.Errorf("%q", got)
	}
}
