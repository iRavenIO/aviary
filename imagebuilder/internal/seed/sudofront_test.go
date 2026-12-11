package seed

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The sudo front of stage R: root owned, mode 0755, in both seeds, and it asks
// for root only without a grant.
func TestSudoFrontIsInEverySeed(t *testing.T) {
	for _, v := range []Values{fixtureValues(), codexValues()} {
		s := render(t, v)
		script, owner, perms := writeFile(t, s.UserData, "/usr/local/bin/sudo")
		if owner != "root:root" || perms != "'0755'" {
			t.Fatalf("owner %s mode %s", owner, perms)
		}
		if !strings.HasPrefix(script, "#!/bin/sh\n") {
			t.Fatal("no sh shebang")
		}
		build, _, _ := writeFile(t, s.UserData, BaseBuildScript)
		if strings.Contains(build, "purge") && strings.Contains(strings.SplitN(build, "apt-get purge", 2)[1], " sudo") {
			t.Fatal("the base build purges sudo")
		}
	}
}

// sudoFront renders the front with its two programs replaced by stubs. The
// stub sudo answers -n true with $SUDO_N and runs anything else with
// $SUDO_STATUS; the stub aviary-request answers root with $REQUEST_STATUS.
func sudoFront(t *testing.T) (script, log string) {
	t.Helper()
	s := render(t, fixtureValues())
	body, _, _ := writeFile(t, s.UserData, "/usr/local/bin/sudo")
	dir := t.TempDir()
	log = filepath.Join(dir, "calls.log")
	stub := func(name, text string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte("#!/bin/sh\n"+text), 0o755); err != nil {
			t.Fatal(err)
		}
		return p
	}
	sudo := stub("sudo", `if [ "$1" = -n ] && [ "$2" = true ]; then exit "$SUDO_N"; fi
{ printf sudo; printf ' [%s]' "$@"; echo; } >> "$STUB_LOG"
exit "$SUDO_STATUS"
`)
	request := stub("aviary-request", `{ printf request; printf ' [%s]' "$@"; echo; } >> "$STUB_LOG"
echo allowed
if [ "$1" = root ]; then exit "$REQUEST_STATUS"; fi
`)
	for old, repl := range map[string]string{"real=/usr/bin/sudo\n": "real=" + sudo + "\n", "request=/usr/local/bin/aviary-request\n": "request=" + request + "\n"} {
		if !strings.Contains(body, old) {
			t.Fatalf("the front has no %q", old)
		}
		body = strings.Replace(body, old, repl, 1)
	}
	return stub("front", strings.TrimPrefix(body, "#!/bin/sh\n")), log
}

func runFront(t *testing.T, sudoN, request, status string, args ...string) (code int, stdout, stderr, calls string) {
	t.Helper()
	script, log := sudoFront(t)
	cmd := exec.Command("/bin/sh", append([]string{script}, args...)...)
	cmd.Env = []string{"PATH=/usr/bin:/bin", "STUB_LOG=" + log, "SUDO_N=" + sudoN, "REQUEST_STATUS=" + request, "SUDO_STATUS=" + status}
	var out, errOut strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &errOut
	err := cmd.Run()
	if ee, ok := err.(*exec.ExitError); ok {
		code = ee.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(log)
	return code, out.String(), errOut.String(), string(b)
}

func TestSudoFrontWithAGrantIsTheRealSudo(t *testing.T) {
	code, _, _, calls := runFront(t, "0", "0", "5", "-i")
	if code != 5 || calls != "sudo [-i]\n" {
		t.Fatalf("code %d calls %q", code, calls)
	}
}

// Review B1 and S2: the front sends the command as a list, with its program
// as an absolute path, runs exactly that and gives it back.
func TestSudoFrontAsksRunsAndReleases(t *testing.T) {
	code, stdout, _, calls := runFront(t, "1", "0", "7", "ls", "-l", "it's", "c=d")
	want := "request [root] [--] [/bin/ls] [-l] [it's] [c=d]\n" +
		"sudo [-n] [/bin/ls] [-l] [it's] [c=d]\n" +
		"request [root-release] [--] [/bin/ls] [-l] [it's] [c=d]\n"
	if code != 7 || calls != want {
		t.Fatalf("code %d calls %q", code, calls)
	}
	if stdout != "" {
		t.Fatalf("aviary-request's answer reached stdout: %q", stdout)
	}
}

// Negative: a denied request runs nothing as root and exits 1.
func TestSudoFrontDenied(t *testing.T) {
	for _, status := range []string{"3", "4", "2"} {
		code, _, stderr, calls := runFront(t, "1", status, "0", "ls", "-l")
		if code != 1 || stderr != "aviary: root was not allowed\n" {
			t.Fatalf("status %s: code %d stderr %q", status, code, stderr)
		}
		if calls != "request [root] [--] [/bin/ls] [-l]\n" {
			t.Fatalf("status %s: calls %q", status, calls)
		}
	}
}

// Negative (review N2): without a session grant, sudo's own options are
// refused before anything is asked, so "once" is never a root shell.
func TestSudoFrontRefusesOptionsWithoutASession(t *testing.T) {
	for _, args := range [][]string{{"-i"}, {"-s"}, {"-e", "/etc/hosts"}, {"-u", "root", "ls"}, {"--", "ls"}, {"-E", "ls"}} {
		code, _, stderr, calls := runFront(t, "1", "0", "0", args...)
		if code != 1 || stderr != "aviary: use plain `sudo <command>`; options need a session grant\n" || calls != "" {
			t.Fatalf("%q: code %d stderr %q calls %q", args, code, stderr, calls)
		}
	}
}

// Negative: a program that is not found asks nothing.
func TestSudoFrontUnknownProgramAsksNothing(t *testing.T) {
	code, _, stderr, calls := runFront(t, "1", "0", "0", "no-such-program-aviary", "x")
	if code != 127 || !strings.Contains(stderr, "no such program") || calls != "" {
		t.Fatalf("code %d stderr %q calls %q", code, stderr, calls)
	}
}

// A name that is also a shell builtin (`true`, the command the front's own messages name) is
// found as a file in PATH and asked for like any program.
func TestSudoFrontFindsABuiltinNameAsAFile(t *testing.T) {
	code, _, stderr, calls := runFront(t, "1", "0", "0", "true")
	if code != 0 || stderr != "" || !strings.HasPrefix(calls, "request [root] [--] [/") ||
		!strings.Contains(calls, "/true]") {
		t.Fatalf("code %d stderr %q calls %q", code, stderr, calls)
	}
}

// Negative: a relative path and a relative PATH entry are never used.
func TestSudoFrontIgnoresRelativePrograms(t *testing.T) {
	for _, name := range []string{"./ls", "bin/ls", "../ls"} {
		code, _, stderr, calls := runFront(t, "1", "0", "0", name)
		if code != 127 || !strings.Contains(stderr, "no such program") || calls != "" {
			t.Fatalf("%q: code %d stderr %q calls %q", name, code, stderr, calls)
		}
	}
}

func TestSudoFrontWithoutArgumentsAsksNothing(t *testing.T) {
	code, _, _, calls := runFront(t, "1", "0", "1")
	if code != 1 || calls != "sudo []\n" {
		t.Fatalf("code %d calls %q", code, calls)
	}
}

// Negative (review B1): a word a rule for one command cannot name is refused
// with a clear message before anything is asked.
func TestSudoFrontRefusesWordsARuleCannotName(t *testing.T) {
	for _, word := range []string{"", "a b", "a\tb", `a\b`, `"x"`, "*", "a?", "[a]", "a]"} {
		code, _, stderr, calls := runFront(t, "1", "0", "0", "ls", "-l", word)
		if code != 1 || !strings.Contains(stderr, "can't be allowed once") || !strings.Contains(stderr, "sudo true") || calls != "" {
			t.Fatalf("%q: code %d stderr %q calls %q", word, code, stderr, calls)
		}
	}
}
