package sift

import (
	"path"
	"regexp"
	"slices"
	"strings"
)

// Program is the first program of a command, after the assignments and the wrappers, by its
// base name.
type Program string

// Args are the words after the program.
type Args []string

// scan is what one pass over a command's text found.
type scan struct {
	words    []string
	compound bool // && || ; | & a newline, ( ) { } , a here-document, a substitution
	redirect bool // a redirect to or from a file (anything but 2>&1 and N>&M)
	unclosed bool // a quote that is not closed
	// cuts are the indexes into words where a new simple command starts (after && || ; | &
	// a newline or a parenthesis).
	cuts []int
}

// scanCommand reads the command's words like a small shell. It never fails: it records what it
// met. A quoted operator is a plain character.
func scanCommand(s string) scan {
	var (
		sc      scan
		cur     strings.Builder
		have    bool // a word is open (an empty "" is a word)
		quoted  bool // the open word had a quote
		allNum  = true
		endWord = func() {
			if have {
				w := cur.String()
				// A lone { or } is the form of a group.
				if !quoted && (w == "{" || w == "}") {
					sc.compound = true
				}
				sc.words = append(sc.words, w)
			}
			cur.Reset()
			have, quoted, allNum = false, false, true
		}
		cut = func() {
			endWord()
			sc.cuts = append(sc.cuts, len(sc.words))
		}
		add = func(c byte) {
			cur.WriteByte(c)
			have = true
			if c < '0' || c > '9' {
				allNum = false
			}
		}
	)
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case ' ', '\t':
			endWord()
		case '\n', '\r':
			cut()
			sc.compound = true
		case ';', '(', ')':
			cut()
			sc.compound = true
		case '|':
			cut()
			sc.compound = true
			for i+1 < len(s) && (s[i+1] == '|' || s[i+1] == '&') {
				i++
			}
		case '&':
			// &> and &>> are file redirects; && and a lone & are compound.
			if i+1 < len(s) && s[i+1] == '>' {
				endWord()
				sc.redirect = true
				continue
			}
			cut()
			sc.compound = true
			for i+1 < len(s) && s[i+1] == '&' {
				i++
			}
		case '<', '>':
			// N>&M and 2>&1 duplicate a descriptor: not a file. The digits before it are part
			// of the redirect, not a word.
			if c == '>' && i+1 < len(s) && s[i+1] == '&' && (!have || (allNum && !quoted)) {
				j := i + 2
				for j < len(s) && s[j] >= '0' && s[j] <= '9' {
					j++
				}
				if j > i+2 && (j == len(s) || s[j] == ' ' || s[j] == '\t') {
					cur.Reset()
					have, quoted, allNum = false, false, true
					i = j - 1
					continue
				}
			}
			if i+1 < len(s) && s[i+1] == '(' {
				sc.compound = true // process substitution
			}
			if c == '<' && i+1 < len(s) && s[i+1] == '<' {
				sc.compound = true // a here-document or here-string
			}
			endWord()
			sc.redirect = true
		case '\\':
			if i+1 >= len(s) {
				add(c)
				continue
			}
			i++
			if s[i] == '\n' { // a line continuation joins the lines
				continue
			}
			quoted = true
			add(s[i])
		case '\'':
			quoted, have = true, true
			j := strings.IndexByte(s[i+1:], '\'')
			if j < 0 {
				sc.unclosed = true
				cur.WriteString(s[i+1:])
				i = len(s)
				continue
			}
			cur.WriteString(s[i+1 : i+1+j])
			allNum = false
			i += j + 1
		case '"':
			quoted, have = true, true
			closed := false
			for i++; i < len(s); i++ {
				d := s[i]
				if d == '"' {
					closed = true
					break
				}
				if d == '`' || (d == '$' && i+1 < len(s) && s[i+1] == '(') {
					sc.compound = true
				}
				if d == '\\' && i+1 < len(s) {
					if n := s[i+1]; n == '"' || n == '\\' || n == '$' || n == '`' {
						i++
						d = n
					} else if n == '\n' {
						i++
						continue
					}
				}
				cur.WriteByte(d)
				allNum = false
			}
			if !closed {
				sc.unclosed = true
			}
		case '`':
			sc.compound = true
			add(c)
		case '$':
			// $( is a substitution; $'...' and $"..." are quotes this reader does not decode
			// (ANSI-C and locale): the words would differ from the shell's.
			if i+1 < len(s) && (s[i+1] == '(' || s[i+1] == '\'' || s[i+1] == '"') {
				sc.compound = true
			}
			add(c)
		default:
			add(c)
		}
	}
	endWord()
	return sc
}

// Redirects tells whether the command has a redirect to or from a file (anything but 2>&1 and
// N>&M).
func Redirects(command string) bool { return scanCommand(command).redirect }

// assignment tells whether w is a VAR=value word.
func assignment(w string) bool {
	i := strings.IndexByte(w, '=')
	if i <= 0 {
		return false
	}
	for j := 0; j < i; j++ {
		c := w[j]
		ok := c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || j > 0 && c >= '0' && c <= '9'
		if !ok {
			return false
		}
	}
	return true
}

// Disabled tells whether AVIARY_SIFT=0 is among the assignments in front of the command.
func Disabled(command string) bool {
	for _, words := range parts(command) {
		for _, w := range words {
			if !assignment(w) {
				break
			}
			if w == "AVIARY_SIFT=0" {
				return true
			}
		}
	}
	return false
}

// parts splits a command into its simple commands (at && || ; | & a newline or a parenthesis),
// each without the words of a group ({ and }). Disabled, CapOnly and RunsRecall look at every
// part, so `cd x && AVIARY_SIFT=0 make` and `cd x && cat f` count.
func parts(command string) [][]string {
	sc := scanCommand(command)
	var out [][]string
	start := 0
	add := func(end int) {
		words := sc.words[start:end]
		for len(words) > 0 && (words[0] == "{" || words[0] == "}") {
			words = words[1:]
		}
		if len(words) > 0 {
			out = append(out, words)
		}
		start = end
	}
	for _, c := range sc.cuts {
		add(c)
	}
	add(len(sc.words))
	return out
}

// RunsRecall tells whether the command runs aviary-sift anywhere in its text, also inside a
// quoted script. Its output is never sifted or stored again.
func RunsRecall(command string) bool { return strings.Contains(command, "aviary-sift") }

// Parse returns the program and the arguments of a simple command, after the leading
// assignments and the wrappers (sudo, time, nice, env, npx, pnpm exec, yarn, uv run,
// python -m, bundle exec). ok is false for a command with a compound form (&& || ; | & a
// newline, parentheses, braces, a here-document, a substitution), any redirect to a file, an
// unclosed quote, or no program at all.
func Parse(command string) (Program, Args, bool) {
	sc := scanCommand(command)
	if sc.compound || sc.redirect || sc.unclosed {
		return "", nil, false
	}
	words := sc.words
	for len(words) > 0 && assignment(words[0]) {
		words = words[1:]
	}
	words = skipWrappers(words)
	if len(words) == 0 {
		return "", nil, false
	}
	return Program(path.Base(words[0])), Args(append([]string(nil), words[1:]...)), true
}

// leadingCD is a `cd` to one folder written without an expansion, followed by `&&`. A folder that
// starts with a dash is not one: `cd -` prints.
var leadingCD = regexp.MustCompile(`^[ \t]*cd[ \t]+(?:[\w./~+@%,:=][\w./~+@%,:=-]*|"[\w./~+@%,:=][\w ./~+@%,:=-]*"|'[\w./~+@%,:=][\w ./~+@%,:=-]*')[ \t]*&&`)

// afterCD returns the command without one leading `cd <folder> &&`. Agents write this form in front
// of most commands, and cd prints nothing when it works, so the output is that of the rest. Only
// the choice of a rule uses it: a command that is run again or rewritten stays
// whole.
func afterCD(command string) string {
	return command[len(leadingCD.FindString(command)):]
}

// valueFlags are the flags of each wrapper that take a value in the next word.
var valueFlags = map[string][]string{
	"sudo": {"-u", "-g", "-h", "-p", "-C", "-r", "-t", "-D", "-R", "-U", "-T", "-c", "-d"},
	"nice": {"-n", "--adjustment"},
	"env":  {"-u", "-C", "-S", "--unset", "--chdir", "--split-string"},
	"time": {"-f", "-o", "--format", "--output"},
	"npx":  {"-p", "--package", "-c", "--call"},
	"uv": {"--python", "-p", "--with", "--with-requirements", "--project", "--directory",
		"--env-file", "--extra", "--group", "--package", "--index", "--no-group", "--with-editable"},
	"timeout": {"-s", "-k", "--signal", "--kill-after"},
	"xargs": {"-I", "-n", "-P", "-d", "-E", "-L", "-s", "-a", "--max-args", "--max-procs",
		"--delimiter", "--arg-file"},
}

// skipFlags skips the flags of a wrapper at the start of words, with the values of the flags
// that take one, and (for env) the assignments.
func skipFlags(wrapper string, words []string) []string {
	for len(words) > 0 {
		w := words[0]
		if w == "--" {
			return words[1:]
		}
		if wrapper == "env" && assignment(w) {
			words = words[1:]
			continue
		}
		if !strings.HasPrefix(w, "-") || w == "-" {
			return words
		}
		words = words[1:]
		takes := false
		for _, f := range valueFlags[wrapper] {
			if w == f {
				takes = true
			}
		}
		if takes && len(words) > 0 {
			words = words[1:]
		}
	}
	return words
}

// skipWrappers drops the wrappers in front of the program, as often as they nest.
func skipWrappers(words []string) []string {
	for depth := 0; depth < 8 && len(words) > 0; depth++ {
		name := path.Base(words[0])
		rest := words[1:]
		switch {
		case name == "sudo" || name == "nice" || name == "env" || name == "time" || name == "npx":
			words = skipFlags(name, rest)
			for name == "env" && len(words) > 0 && assignment(words[0]) {
				words = words[1:]
			}
		case name == "pnpm" && len(rest) > 0 && rest[0] == "exec":
			words = skipFlags("pnpm", rest[1:])
		case name == "yarn":
			words = skipFlags("yarn", rest)
			if len(words) > 0 && (words[0] == "run" || words[0] == "exec") {
				words = skipFlags("yarn", words[1:])
			}
		case name == "bundle" && len(rest) > 0 && rest[0] == "exec":
			words = skipFlags("bundle", rest[1:])
		case name == "uv" && len(rest) > 0 && rest[0] == "run":
			words = skipFlags("uv", rest[1:])
		case strings.HasPrefix(name, "python") && len(rest) >= 2 && rest[0] == "-m":
			// python -m pytest gives pytest.
			return rest[1:]
		default:
			return words
		}
		// A wrapper's own assignments (env A=b) were skipped above; plain ones follow it.
		for len(words) > 0 && assignment(words[0]) {
			words = words[1:]
		}
	}
	return words
}

// CapOnly tells whether the command reads something the agent asked to read (cat, head, tail,
// less, sed -n, git diff, git show, aviary-sift recall). Such output gets the cap only: no
// generic pass and no rule.
//
// Any part of a compound command counts (`cd x && cat f`, `cat f | grep x`): the output then
// holds text the agent asked to read, so only the cap runs.
func CapOnly(command string) bool {
	for _, words := range parts(command) {
		words = runs(words)
		if len(words) > 0 && reads(Program(path.Base(words[0])), Args(words[1:])) {
			return true
		}
	}
	return false
}

// runs gives the program a simple command runs and its words: behind the assignments, the
// wrappers, the keywords of the shell, and timeout, command, xargs and find -exec.
func runs(words []string) []string {
	for depth := 0; depth < 16 && len(words) > 0; depth++ {
		if assignment(words[0]) {
			words = words[1:]
			continue
		}
		if next := skipWrappers(words); len(next) != len(words) {
			words = next
			continue
		}
		switch rest := words[1:]; path.Base(words[0]) {
		case "do", "while", "until", "if", "elif", "then", "else", "!", "{":
			words = rest
		case "command", "xargs":
			words = skipFlags(path.Base(words[0]), rest)
		case "timeout":
			if words = skipFlags("timeout", rest); len(words) > 0 {
				words = words[1:] // the time
			}
		case "find":
			i := slices.IndexFunc(rest, func(w string) bool {
				return w == "-exec" || w == "-execdir" || w == "-ok" || w == "-okdir"
			})
			if i < 0 {
				return words
			}
			words = rest[i+1:]
		default:
			return words
		}
	}
	return words
}

// reads tells whether one simple command reads something the agent asked to read.
func reads(p Program, a Args) bool {
	switch p {
	case "cat", "head", "tail", "less", "more", "nl", "awk", "bat", "od", "xxd", "hexdump",
		"strings", "jq", "yq", "base64", "diff":
		return true
	case "sed":
		for _, w := range a {
			if w == "-n" || (strings.HasPrefix(w, "-") && !strings.HasPrefix(w, "--") && strings.Contains(w, "n")) {
				return true
			}
		}
	case "git":
		// Skip the global options of git to reach the subcommand.
		for i := 0; i < len(a); i++ {
			w := a[i]
			switch {
			case w == "-C" || w == "-c" || w == "--git-dir" || w == "--work-tree" || w == "--namespace":
				i++
			case strings.HasPrefix(w, "-"):
			default:
				return w == "diff" || w == "show"
			}
		}
	case "aviary-sift":
		return len(a) > 0 && a[0] == "recall"
	}
	return false
}
