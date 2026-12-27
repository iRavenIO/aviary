package sift

import (
	"path"
	"strings"
)

// Rewrite returns the command that runs command through `aviary-sift run`, and false when the
// command must run as the agent wrote it. It is true only for a simple command (no compound form,
// redirect, substitution, here-document, ANSI-C or locale quote, or unclosed quote) of one line
// under RewriteBytes with no NUL, that a rule of the smart level matches, that is not read by the
// cap only, not switched off with AVIARY_SIFT=0 and does not run aviary-sift, with:
//   - no sudo, doas, su, pkexec, and no `time` keyword in front;
//   - no `env` with an option, and no assignment of a name that changes which code runs
//     (see codeNames);
//   - no unquoted $ { * ? [ ~ and no backquote anywhere (the shell would expand them before
//     the program sees them, and Codex's check sees only the new text);
//   - no option of the program that runs another program or loads code (runsCode).
//
// The text after `--` is the agent's own text, unchanged; leading VAR=value words stay in front
// of aviary-sift, so the program still gets them.
func Rewrite(command string) (string, bool) {
	if command == "" || len(command) >= RewriteBytes || strings.ContainsAny(command, "\n\r\x00") {
		return "", false
	}
	if Disabled(command) || CapOnly(command) || RunsRecall(command) || expands(command) {
		return "", false
	}
	p, a, ok := Parse(command)
	if !ok || runsCode(p, a) {
		return "", false
	}
	// Only VAR=value words (of allowed names), then the program itself or one of the equal forms
	// the rules know. No wrapper in any position: env, nice, time, timeout, sudo and the others
	// could run something else that Codex's own check would have seen.
	words := scanCommand(command).words
	i := 0
	for i < len(words) && assignment(words[i]) {
		if codeName(words[i]) {
			return "", false
		}
		i++
	}
	if !plainForm(words[i:], p, len(a)) {
		return "", false
	}
	set, err := builtin()
	if err != nil || set.match(p, a) == nil || wrapperOptions(command, len(a)) {
		return "", false
	}
	start, ok := afterAssignments(command)
	if !ok {
		return "", false
	}
	rest := command[start:]
	// `time` is a keyword of the shell: behind aviary-sift it would be a program of that name.
	if first := scanCommand(rest).words; len(first) == 0 || first[0] == "time" || strings.HasPrefix(rest, "-") {
		return "", false
	}
	prefix := strings.TrimSpace(command[:start])
	if prefix != "" {
		prefix += " "
	}
	return prefix + RunPath + " run -- " + rest, true
}

// plainForm tells whether words are the program p with its n arguments, as `p ...`, `python -m p
// ...` (python, python3), `npx p ...` or `pnpm exec p ...`.
func plainForm(words []string, p Program, n int) bool {
	if len(words) == 0 {
		return false
	}
	head := path.Base(words[0])
	switch {
	case head == string(p) && len(words) == n+1:
		return true
	case (head == "python" || head == "python3") && len(words) == n+3 && words[1] == "-m" && words[2] == string(p):
		return true
	case head == "npx" && len(words) == n+2 && words[1] == string(p):
		return true
	case head == "pnpm" && len(words) == n+3 && words[1] == "exec" && words[2] == string(p):
		return true
	}
	return false
}

// codeNames are the prefixes of variable names that change which program or code runs. Beyond
// the usual list (GO*, LD_*, DYLD_*, PATH, AVIARY_*, BASH_*, ENV, IFS): the
// names of npm, pytest and cargo that load code are added.
// Also in the list: GIT_, NODE_, RIPGREP_, EDITOR, VISUAL, PAGER, CC and CXX.
var codeNames = []string{"GO", "LD_", "DYLD_", "AVIARY_", "BASH_", "NPM_CONFIG_", "PYTEST_",
	"CARGO_", "RUSTC", "RUSTFLAGS", "NODE_", "PYTHON", "SHELLOPTS", "GIT_", "RIPGREP_",
	"EDITOR", "VISUAL", "PAGER", "CC", "CXX"}

// codeName tells whether the assignment w sets a name of codeNames, PATH, ENV or IFS.
func codeName(w string) bool {
	name, _, _ := strings.Cut(w, "=")
	upper := strings.ToUpper(name)
	switch upper {
	case "PATH", "ENV", "IFS":
		return true
	}
	for _, p := range codeNames {
		if strings.HasPrefix(upper, p) {
			return true
		}
	}
	return false
}

// expands tells whether the raw command has a character the shell expands outside single quotes
// ($ and the backquote also inside double quotes): $ { * ? [ ~ `. A backslash in front makes a
// character plain.
func expands(command string) bool {
	inDouble := false
	for i := 0; i < len(command); i++ {
		c := command[i]
		switch {
		case c == '\\':
			i++
		case c == '\'' && !inDouble:
			j := strings.IndexByte(command[i+1:], '\'')
			if j < 0 {
				return true
			}
			i += j + 1
		case c == '"':
			inDouble = !inDouble
		case c == '$' || c == '`':
			return true
		case !inDouble && strings.IndexByte("{*?[~", c) >= 0:
			return true
		}
	}
	return inDouble
}

// listed tells whether arg is one of the options (an exact name, name=value, or for a long name
// with prefixes a prefix of at least three characters after the dashes when prefixes is set).
func listed(arg string, names []string, prefixes bool) bool {
	name, _, _ := strings.Cut(arg, "=")
	for _, n := range names {
		if name == n {
			return true
		}
		// A short option with its value attached: -pfoo, -Zflag.
		if len(n) == 2 && n[0] == '-' && n[1] != '-' && len(arg) > 2 && arg[:2] == n && !strings.HasPrefix(arg, "--") {
			return true
		}
		if prefixes && strings.HasPrefix(n, "--") && strings.HasPrefix(name, "--") && len(name) >= 5 && strings.HasPrefix(n, name) {
			return true
		}
	}
	return false
}

// runsCode tells whether the command has an option that runs another program or loads code, for
// the programs the rules match. Such a command is not rewritten.
func runsCode(p Program, a Args) bool {
	hasOpt := func(names []string, prefixes bool) bool {
		// No stop at `--`: an option's value may be `--`, and what follows is still read.
		for _, w := range a {
			if strings.HasPrefix(w, "-") && listed(w, names, prefixes) {
				return true
			}
		}
		return false
	}
	switch p {
	case "find":
		return hasOpt([]string{"-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls"}, false)
	case "rg":
		return hasOpt([]string{"--pre", "--pre-glob", "--hostname-bin"}, false)
	case "go":
		// go accepts one or two dashes.
		names := []string{"-exec", "-toolexec", "-vettool", "-overlay"}
		for _, n := range names {
			names = append(names, "-"+n)
		}
		return hasOpt(names, false)
	case "cargo":
		return hasOpt([]string{"--config", "-Z"}, false)
	case "git":
		return gitRunsCode(a)
	case "pytest", "py.test":
		if hasOpt([]string{"-p", "--rootdir", "-c", "--confcutdir", "-o"}, true) {
			return true
		}
		// A cluster of short flags may end in one of them: -vp name.
		for _, w := range a {
			if strings.HasPrefix(w, "-") && !strings.HasPrefix(w, "--") && strings.ContainsAny(w[1:], "pco") {
				return true
			}
		}
	case "pip", "pip3":
		return hasOpt([]string{"--python"}, true)
	case "npm", "pnpm":
		return hasOpt([]string{"--script-shell", "--node-options"}, false)
	case "tsc":
		return hasOpt([]string{"-b", "--build", "-w", "--watch"}, false)
	}
	return false
}

// gitRunsCode: any option before the subcommand except -C, the listed options anywhere (and an
// unknown long option that is a prefix of one), and commit with -e or --edit (an editor).
func gitRunsCode(a Args) bool {
	names := []string{"-c", "--exec-path", "--upload-pack", "--receive-pack", "--config-env"}
	sub := ""
	for i := 0; i < len(a); i++ {
		w := a[i]
		if w == "-C" {
			i++
			continue
		}
		if strings.HasPrefix(w, "-") {
			return true
		}
		sub = w
		a = a[i+1:]
		break
	}
	for _, w := range a {
		if strings.HasPrefix(w, "-") && listed(w, names, true) {
			return true
		}
		if sub == "commit" {
			if name, _, _ := strings.Cut(w, "="); name == "--edit" || strings.HasPrefix(name, "--ed") && strings.HasPrefix("--edit", name) {
				return true
			}
			if strings.HasPrefix(w, "-") && !strings.HasPrefix(w, "--") {
				for _, c := range w[1:] {
					if c == 'e' {
						return true
					}
					if strings.ContainsRune("mFcCtuS", c) {
						break // the rest is the option's value
					}
				}
			}
		}
	}
	return false
}

// afterAssignments returns the byte offset of the first word that is not a VAR=value
// assignment, in the raw text. It reads words with the quoting of scanCommand (single and double
// quotes, a backslash); the caller has checked that the command parses as simple.
func afterAssignments(command string) (int, bool) {
	i := 0
	for {
		for i < len(command) && (command[i] == ' ' || command[i] == '\t') {
			i++
		}
		if i >= len(command) {
			return i, false
		}
		start := i
		var word strings.Builder
		for i < len(command) && command[i] != ' ' && command[i] != '\t' {
			switch c := command[i]; c {
			case '\'':
				j := strings.IndexByte(command[i+1:], '\'')
				if j < 0 {
					return 0, false
				}
				word.WriteString(command[i+1 : i+1+j])
				i += j + 2
			case '"':
				j := i + 1
				for j < len(command) && command[j] != '"' {
					if command[j] == '\\' && j+1 < len(command) {
						j++
					}
					word.WriteByte(command[j])
					j++
				}
				if j >= len(command) {
					return 0, false
				}
				i = j + 1
			case '\\':
				if i+1 < len(command) {
					word.WriteByte(command[i+1])
				}
				i += 2
			default:
				word.WriteByte(c)
				i++
			}
		}
		// A quoted name is no assignment for the shell; assignment() checks the name's letters,
		// and the raw word must start with them too.
		w := word.String()
		if !assignment(w) || !strings.HasPrefix(command[start:], w[:strings.IndexByte(w, '=')+1]) {
			return start, true
		}
	}
}
