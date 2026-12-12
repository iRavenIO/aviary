package run

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Review B1: the rule names exactly the command shown, with sudoers' special
// characters escaped, and "" when there is no argument (no argument in a
// sudoers rule would mean any argument).
func TestRootCommandRule(t *testing.T) {
	owners := rootOwners()
	for _, c := range []struct {
		argv        []string
		shown, rule string
	}{
		{[]string{"/bin/echo"}, "/bin/echo", `agent ALL=(root) NOPASSWD: /bin/echo ""` + "\n"},
		{[]string{"/bin/echo", "install", "-y", "jq"}, "/bin/echo install -y jq",
			"agent ALL=(root) NOPASSWD: /bin/echo install -y jq\n"},
		{[]string{"/bin/echo", "a,b", "c:d", "e=f", "g#h"}, "/bin/echo a,b c:d e=f 'g#h'",
			`agent ALL=(root) NOPASSWD: /bin/echo a\,b c\:d e\=f g\#h` + "\n"},
		{[]string{"/bin/echo", "it's", "$HOME", "a|b"}, `/bin/echo 'it'\''s' '$HOME' 'a|b'`,
			"agent ALL=(root) NOPASSWD: /bin/echo it's $HOME a|b\n"},
		{[]string{"echo", "x"}, "/bin/echo x", "agent ALL=(root) NOPASSWD: /bin/echo x\n"},
	} {
		cmd, err := parseRootCommand(c.argv, owners)
		if err != nil {
			t.Fatalf("%q: %v", c.argv, err)
		}
		if cmd.shown != c.shown || cmd.canon != c.shown || cmd.cut || cmd.rule != c.rule {
			t.Fatalf("%q: shown %q rule %q cut %v", c.argv, cmd.shown, cmd.rule, cmd.cut)
		}
	}
}

// Negative (review B1): arguments a rule cannot name exactly, relative and
// unclean paths, unknown programs and sudo itself are refused.
func TestRootCommandRefusals(t *testing.T) {
	owners := rootOwners()
	for _, argv := range [][]string{
		{}, {""}, {"bin/echo"}, {"./echo"}, {"/bin/../bin/echo"}, {"/bin//echo"}, {"/bin/echo/"},
		{"/no/such/program"}, {"no-such-program-aviary"}, {"/bin/ech o"}, {"/bin/echo\n"},
		{"/bin"}, {"/etc/hosts"},
		{"/bin/echo", "a b"}, {"/bin/echo", "a\tb"}, {"/bin/echo", ""}, {"/bin/echo", "*"},
		{"/bin/echo", "a?"}, {"/bin/echo", "[a]"}, {"/bin/echo", `a\b`}, {"/bin/echo", `"x"`},
		{"/bin/echo", "^x", "y$"}, {"/bin/echo", "a\u202eb"}, {"/bin/echo", "a\u200bb"},
		{"/bin/echo", "a\x00b"}, {"/bin/echo", "a\xffb"}, {"/bin/echo", "a b"},
		{"sudo"}, {"/usr/bin/sudo", "-i"}, {"sudoedit", "/etc/shadow"},
	} {
		if cmd, err := parseRootCommand(argv, owners); err == nil {
			t.Errorf("%q taken: rule %q", argv, cmd.rule)
		}
	}
	// A caret only matters at the start of the first argument.
	if _, err := parseRootCommand([]string{"/bin/echo", "x", "^y"}, owners); err != nil {
		t.Fatal(err)
	}
}

// Negative (review B1): a program in a folder others may write, a program
// others may write and a link through such a folder are refused; the same
// program in a closed folder is taken.
func TestRootCommandTrustedPath(t *testing.T) {
	owners := rootOwners()
	dir := t.TempDir()
	prog := filepath.Join(dir, "tool")
	if err := os.WriteFile(prog, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if !safePath(prog) {
		t.Skipf("the temporary folder %q has characters a rule cannot name", dir)
	}
	if _, err := parseRootCommand([]string{prog}, owners); err != nil {
		t.Fatalf("closed folder refused: %v", err)
	}
	if err := os.Chmod(prog, 0o777); err != nil {
		t.Fatal(err)
	}
	if _, err := parseRootCommand([]string{prog}, owners); err == nil || !strings.Contains(err.Error(), "written by others") {
		t.Fatalf("a program others may write was taken: %v", err)
	}
	if err := os.Chmod(prog, 0o755); err != nil {
		t.Fatal(err)
	}
	open := filepath.Join(dir, "open")
	if err := os.Mkdir(open, 0o777); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(open, 0o777); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(open, "tool")
	if err := os.Symlink(prog, link); err != nil {
		t.Fatal(err)
	}
	if _, err := parseRootCommand([]string{link}, owners); err == nil {
		t.Fatal("a link in a folder others may write was taken")
	}
	// A link in a closed folder to a program in an open one.
	inOpen := filepath.Join(open, "real")
	if err := os.WriteFile(inOpen, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	closed := filepath.Join(dir, "closed")
	if err := os.Symlink(inOpen, closed); err != nil {
		t.Fatal(err)
	}
	if _, err := parseRootCommand([]string{closed}, owners); err == nil {
		t.Fatal("a link to a program in a folder others may write was taken")
	}
	// Owned by someone else (here: no uid in owners matches).
	if _, err := parseRootCommand([]string{prog}, []uint32{4_000_000}); err == nil {
		t.Fatal("a program of another owner was taken")
	}
}

func TestShellQuote(t *testing.T) {
	for in, want := range map[string]string{
		"abc": "abc", "a-b_c.d/e:f,g=h+i@j%k": "a-b_c.d/e:f,g=h+i@j%k", "": "''",
		"a b": "'a b'", "it's": `'it'\''s'`, "$x": "'$x'", "é": "'é'", "a;b": "'a;b'",
	} {
		if got := shellQuote(in); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
}
