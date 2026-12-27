package sift

// The rules of the smart level (ADR 0012). A rule is data: one file of rules/,
// embedded in the binary.
//
// A line is protected when it matches the error set of the rule's family, one of `always`, or
// lies in a block of `keepBlocks`. A protected line is never left out. Any other line is left out
// when it matches `dropLines`, or when the rule has a keep operation (keepLines, keepBlocks,
// keepFirst, keepLast) and none of them keeps it. The kept lines stay in their order; each gap is
// one marker line.
//
// `keepBlocks` alone only protects its lines. `dropBlocks` leaves out a whole block that ends in a pass: the lines from `start` to the result
// lines (`end`) when every result line matches `passed`. A block with a protected line or a line
// of `unless` stays, and in a text with a line of `never` (tests run side by side) every block
// stays.
//
// `keepPerBlock` keeps the heading of each block of lines and that many of its entries, so that a
// long listing says for each folder how many it left out. `group` rewrites lines without losing
// any: "file" writes the path of equal `path:text` lines once, "folder" the folder of equal paths
// once, "tree" draws a tree with indentation alone. A protected line is never rewritten.
//
// A rule with `always` patterns (the summary of a program) only works on a text that holds one:
// a text of another shape, as of a run that was killed, is left as it is.

import (
	"bytes"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"path"
	"regexp"
	"slices"
	"strings"
	"sync"
	"unicode/utf8"
)

const (
	// gapMarker is the one line that stands for the lines left out at one place.
	gapMarker = "[... %d lines left out]"
	gapOne    = "[... 1 line left out]"
	// A rule's result is used only when it is this much smaller than the generic result, in
	// bytes and in percent, with the recall line counted.
	minSavedBytes   = 512
	minSavedPercent = 20
)

// errorSets are the error lines of each family. A rule names its family.
var errorSets = map[string]*regexp.Regexp{
	"tests": regexp.MustCompile(`^E(\s|$)|^>|\b(FAIL|FAILED|ERROR|INTERNALERROR)\b|\b[A-Za-z0-9_.]*(Error|Exception)\b` +
		`|(?i:\b(error|fatal):|\bpanic|^\s*traceback\b|segmentation fault|core dumped)|^--- FAIL`),
	"build": regexp.MustCompile(`(?i)\b(errors?|warnings?|fatal|failed|failure|panic(ked)?)\b|ERR!|\bundefined\b` +
		`|\bcannot\b|\bnot found\b|^\s*\^`),
	"git": regexp.MustCompile(`(?i)\b(error|fatal|rejected|conflict|failed|denied|abort(ed|ing)?)\b|^(hint|warning):`),
	// Not the word "error" alone: a listing holds files such as error.go.
	"files": regexp.MustCompile(`^(find|ls|grep|rg|tree): |Permission denied|No such file or directory|Input/output error`),
}

// globalValueFlags are the flags of a program before its subcommand that take the next word.
var globalValueFlags = map[string][]string{
	"git":   {"-C", "--git-dir", "--work-tree", "--namespace"},
	"go":    {"-C"},
	"cargo": {"-C", "-Z", "--color", "--config", "--manifest-path"},
	"npm":   {"-C", "--prefix", "-w", "--workspace"},
	"pnpm":  {"-C", "--dir", "--filter", "-F"},
	"pip":   {"--python", "--log", "--proxy", "--cache-dir"},
}

type ruleFile struct {
	Name   string `json:"name"`
	Family string `json:"family"`
	Match  []struct {
		Program string `json:"program"`
		// Sub is the subcommand; empty for a program without one.
		Sub string `json:"sub"`
	} `json:"match"`
	// Off are the flags that switch the rule off, above all those that ask for output for
	// programs. `--x` also matches `--x=v` and its abbreviations; `-x` matches `-x` and `-x=v`,
	// and with ShortClusters any group of short flags that holds x.
	Off []string `json:"off"`
	// Need are flags of which one must be there, as -R of `ls`.
	Need          []string `json:"need"`
	ShortClusters bool     `json:"shortClusters"`
	DropLines     []string `json:"dropLines"`
	// BlocksOff are flags under which no block of dropBlocks is left out.
	BlocksOff  []string `json:"blocksOff"`
	DropBlocks []struct {
		Start  string `json:"start"`
		End    string `json:"end"`
		Passed string `json:"passed"`
		Unless string `json:"unless"`
		Never  string `json:"never"`
		// Holds, when set, must match a line of the block, as the title of a box.
		Holds string `json:"holds"`
	} `json:"dropBlocks"`
	KeepLines  []string `json:"keepLines"`
	KeepBlocks []struct {
		Start string `json:"start"`
		// End is the last line of the block; without a match the block runs to the end.
		End string `json:"end"`
	} `json:"keepBlocks"`
	KeepFirst int `json:"keepFirst"`
	KeepLast  int `json:"keepLast"`
	// KeepPerBlock is the number of entries kept in each block between blank lines.
	KeepPerBlock int      `json:"keepPerBlock"`
	Group        string   `json:"group"`
	Always       []string `json:"always"`
}

type block struct{ start, end *regexp.Regexp }

// passBlock is one operation of dropBlocks; unless and never may be nil.
type passBlock struct{ start, end, passed, unless, never, holds *regexp.Regexp }

type rule struct {
	ruleFile
	errors             *regexp.Regexp
	drop, keep, always []*regexp.Regexp
	blocks             []block
	passing            []passBlock
}

// ruleSet maps "program" or "program sub" to its rule.
type ruleSet map[string]*rule

//go:embed rules/*.json
var ruleFiles embed.FS

var builtin = sync.OnceValues(func() (ruleSet, error) { return loadRules(ruleFiles, "rules") })

// builtinRules is the RuleFunc of the embedded rules. A load error means no rule.
func builtinRules(p Program, a Args, in Input, stdout, stderr string) (string, string, string, int, bool) {
	set, err := builtin()
	if err != nil {
		return stdout, stderr, "", 0, false
	}
	return set.apply(p, a, in, stdout, stderr)
}

// loadRules reads every rule of dir. One bad file, or two rules for the same command, is an
// error of the whole set.
func loadRules(fsys fs.FS, dir string) (ruleSet, error) {
	entries, err := fs.ReadDir(fsys, dir)
	if err != nil {
		return nil, err
	}
	set := ruleSet{}
	for _, e := range entries {
		data, err := fs.ReadFile(fsys, path.Join(dir, e.Name()))
		if err != nil {
			return nil, err
		}
		r, err := parseRule(data)
		if err != nil {
			return nil, fmt.Errorf("rule %s: %w", e.Name(), err)
		}
		for _, m := range r.Match {
			key := strings.TrimSpace(m.Program + " " + m.Sub)
			// A program matches either whole or by subcommand, so no command has two rules.
			for other := range set {
				program, sub, _ := strings.Cut(other, " ")
				if program == m.Program && (sub == m.Sub || sub == "" || m.Sub == "") {
					return nil, fmt.Errorf("rule %s: a second rule for %q", e.Name(), key)
				}
			}
			set[key] = r
		}
	}
	return set, nil
}

func parseRule(data []byte) (*rule, error) {
	r := &rule{}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&r.ruleFile); err != nil {
		return nil, err
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return nil, errors.New("text after the rule")
	}
	r.errors = errorSets[r.Family]
	switch {
	case r.Name == "":
		return nil, errors.New("no name")
	case r.errors == nil:
		return nil, fmt.Errorf("unknown family %q", r.Family)
	case len(r.Match) == 0:
		return nil, errors.New("no match")
	case r.Group != "" && r.Group != groupFile && r.Group != groupFolder && r.Group != groupTree:
		return nil, fmt.Errorf("unknown group %q", r.Group)
	case r.KeepFirst < 0 || r.KeepLast < 0 || r.KeepPerBlock < 0:
		return nil, errors.New("negative count")
	case len(r.DropLines)+len(r.KeepLines)+len(r.KeepBlocks)+r.KeepFirst+r.KeepLast+r.KeepPerBlock+len(r.Group)+len(r.DropBlocks) == 0:
		return nil, errors.New("no operation")
	}
	for _, m := range r.Match {
		if m.Program == "" || strings.ContainsRune(m.Program+m.Sub, ' ') {
			return nil, errors.New("bad match")
		}
	}
	var bad error
	compile := func(pattern string) *regexp.Regexp {
		re, err := regexp.Compile(pattern)
		if err == nil && pattern == "" {
			err = errors.New("empty pattern")
		}
		if err != nil && bad == nil {
			bad = err
		}
		return re
	}
	all := func(patterns []string) (out []*regexp.Regexp) {
		for _, p := range patterns {
			out = append(out, compile(p))
		}
		return out
	}
	r.drop, r.keep, r.always = all(r.DropLines), all(r.KeepLines), all(r.Always)
	for _, b := range r.KeepBlocks {
		r.blocks = append(r.blocks, block{compile(b.Start), compile(b.End)})
	}
	optional := func(pattern string) *regexp.Regexp {
		if pattern == "" {
			return nil
		}
		return compile(pattern)
	}
	for _, b := range r.DropBlocks {
		r.passing = append(r.passing, passBlock{compile(b.Start), compile(b.End), compile(b.Passed),
			optional(b.Unless), optional(b.Never), optional(b.Holds)})
	}
	return r, bad
}

// refused tells whether the command has a form that runs or changes something else, for which no
// rule may match, whatever a rule file says.
func refused(p Program, a Args) bool {
	for _, w := range a {
		name, _, _ := strings.Cut(w, "=")
		switch p {
		case "find":
			switch w {
			case "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls":
				return true
			}
		case "rg":
			if name == "--pre" {
				return true
			}
		case "git":
			// -c with its value attached too. Also a -c after the subcommand: less is saved,
			// nothing is risked.
			if strings.HasPrefix(w, "-c") || name == "--exec-path" || name == "--config-env" {
				return true
			}
		}
	}
	return false
}

// subcommand is the first word after the global flags of the program.
func subcommand(p Program, a Args) string {
	for i := 0; i < len(a); i++ {
		switch w := a[i]; {
		case slices.Contains(globalValueFlags[string(p)], w):
			i++
		case strings.HasPrefix(w, "-"), p == "cargo" && strings.HasPrefix(w, "+"):
		default:
			return w
		}
	}
	return ""
}

func (s ruleSet) match(p Program, a Args) *rule {
	if refused(p, a) {
		return nil
	}
	r := s[string(p)]
	if r == nil {
		if sub := subcommand(p, a); sub != "" {
			r = s[string(p)+" "+sub]
		}
	}
	if r == nil || has(a, r.Off, r.ShortClusters) || len(r.Need) > 0 && !has(a, r.Need, r.ShortClusters) {
		return nil
	}
	return r
}

// has tells whether one of the flags is among the arguments.
func has(a Args, flags []string, clusters bool) bool {
	for _, w := range a {
		if !strings.HasPrefix(w, "-") {
			continue
		}
		name, _, _ := strings.Cut(w, "=")
		long := strings.HasPrefix(name, "--")
		for _, f := range flags {
			switch {
			case name == f:
				return true
			case long && len(name) >= 4 && strings.HasPrefix(f, name):
				return true
			case !long && clusters && len(f) == 2 && f[0] == '-' && f[1] != '-' &&
				strings.IndexByte(name[1:], f[1]) >= 0:
				return true
			}
		}
	}
	return false
}

// wrapperOptions tells whether npx, `pnpm exec` or `uv run` in front of the program has an
// option of its own: it may change what is printed, so no rule matches. args is the number of
// the program's arguments.
func wrapperOptions(command string, args int) bool {
	words := scanCommand(command).words
	words = words[:max(len(words)-args-1, 0)]
	for i, w := range words {
		next := len(words)
		switch name := path.Base(w); {
		case name == "npx":
			next = i + 1
		case name == "pnpm" && i+1 < len(words) && words[i+1] == "exec",
			name == "uv" && i+1 < len(words) && words[i+1] == "run":
			next = i + 2
		}
		if next < len(words) && strings.HasPrefix(words[next], "-") {
			return true
		}
	}
	return false
}

// passed marks the lines of the blocks that ended in a pass.
func (r *rule) passed(lines []string) []bool {
	drop := make([]bool, len(lines))
	matches := func(re *regexp.Regexp, line string) bool { return re != nil && re.MatchString(line) }
	for _, b := range r.passing {
		if slices.ContainsFunc(lines, func(l string) bool { return matches(b.never, l) }) {
			continue
		}
		for i := 0; i < len(lines); i++ {
			if !b.start.MatchString(lines[i]) {
				continue
			}
			end := i + 1
			for end < len(lines) && !b.end.MatchString(lines[end]) {
				end++
			}
			if end == len(lines) { // no result, as after a crash: the block stays
				break
			}
			pass := true
			for ; end < len(lines) && b.end.MatchString(lines[end]); end++ {
				pass = pass && b.passed.MatchString(lines[end])
			}
			if b.holds != nil {
				pass = pass && slices.ContainsFunc(lines[i:end], b.holds.MatchString)
			}
			for _, line := range lines[i:end] {
				pass = pass && !r.errors.MatchString(line) && !matchAny(r.always, line) && !matches(b.unless, line)
			}
			for j := i; pass && j < end; j++ {
				drop[j] = true
			}
			i = end - 1
		}
	}
	return drop
}

// apply is the rule pass. Each of the two texts is filtered by itself. ok is false when no rule
// matches or the result does not earn its place.
func (s ruleSet) apply(p Program, a Args, in Input, stdout, stderr string) (string, string, string, int, bool) {
	r := s.match(p, a)
	if r == nil || wrapperOptions(in.Command, len(a)) {
		return stdout, stderr, "", 0, false
	}
	if has(a, r.BlocksOff, false) {
		without := *r
		without.passing = nil
		r = &without
	}
	out, n := r.filter(stdout)
	errOut, m := r.filter(stderr)
	left := n + m
	if out == stdout && errOut == stderr || !earns(len(stdout)+len(stderr), len(out)+len(errOut), left) {
		return stdout, stderr, "", 0, false
	}
	return out, errOut, r.Name, left, true
}

// earns tells whether a result of after bytes, with its recall line, is enough smaller than the
// generic result of before bytes.
func earns(before, after, left int) bool {
	saved := before - after - RecallLineBytes(left) - 1
	return saved >= minSavedBytes && saved*100 >= before*minSavedPercent
}

func matchAny(res []*regexp.Regexp, line string) bool {
	return slices.ContainsFunc(res, func(re *regexp.Regexp) bool { return re.MatchString(line) })
}

// filter returns the text with the lines the rule leaves out replaced by markers, and the number
// of those lines.
func (r *rule) filter(text string) (string, int) {
	if text == "" || strings.IndexByte(text, 0) >= 0 || !utf8.ValidString(text) {
		return text, 0
	}
	body, trailing := strings.CutSuffix(text, "\n")
	lines := strings.Split(body, "\n")
	if len(r.always) > 0 && !slices.ContainsFunc(lines, func(l string) bool { return matchAny(r.always, l) }) {
		return text, 0
	}
	// The blocks only protect; they do not make every other line go.
	keeps := len(r.keep)+r.KeepFirst+r.KeepLast > 0
	var out []string
	var kind []bool // whether the line of out may be rewritten
	left, gap := 0, 0
	flush := func() {
		if gap > 0 {
			marker := gapOne
			if gap > 1 {
				marker = fmt.Sprintf(gapMarker, gap)
			}
			out, kind = append(out, marker), append(kind, false)
			left, gap = left+gap, 0
		}
	}
	var open *block
	passed := r.passed(lines)
	pos := 0      // the line's place in its block of non-blank lines
	last := false // the line before was kept
	for i, line := range lines {
		inBlock := open != nil
		if open != nil && open.end.MatchString(line) {
			open = nil
		}
		// The end line of one block can start the next.
		if open == nil {
			for j := range r.blocks {
				if r.blocks[j].start.MatchString(line) {
					open, inBlock = &r.blocks[j], true
					break
				}
			}
		}
		protected := inBlock || r.errors.MatchString(line) || matchAny(r.always, line)
		kept := !keeps || matchAny(r.keep, line) || i < r.KeepFirst || i >= len(lines)-r.KeepLast
		if r.KeepPerBlock > 0 {
			kept = line == "" || pos <= r.KeepPerBlock
			if pos++; line == "" {
				pos = 0
			}
		}
		// The note of the generic pass goes where its line goes: after a gap it would name the
		// wrong line. It is not a line of the source.
		if strings.HasPrefix(line, repeatNote) {
			if last {
				out, kind = append(out, line), append(kind, false)
			}
			continue
		}
		last = !passed[i] && (protected || kept && !matchAny(r.drop, line))
		if last {
			flush()
			out, kind = append(out, line), append(kind, !protected)
		} else {
			gap++
		}
	}
	flush()
	switch r.Group {
	case groupFile:
		out = grouped(out, kind, fileLine, ":")
	case groupFolder:
		out = grouped(out, kind, folderLine, "")
	case groupTree:
		for i, line := range out {
			if m := treeLine.FindStringSubmatch(line); kind[i] && m != nil {
				out[i] = strings.Repeat("  ", utf8.RuneCountInString(m[1])/4+1) + line[len(m[0]):]
			}
		}
	}
	result := strings.Join(out, "\n")
	if trailing {
		result += "\n"
	}
	return result, left
}

const (
	groupFile   = "file"
	groupFolder = "folder"
	groupTree   = "tree"
)

var (
	// A path with a folder in it, so that a text such as `key: value` is not taken for one.
	// A path may hold a `:`, so the split is taken only where it is certain: nothing after it
	// holds another one, or a line number follows.
	fileLine = regexp.MustCompile(`^([^:\s]*/[^:\s]*):([0-9]+:.*|[^:]*)$`)
	// What follows the number is again a path with a line number: the split was inside a path
	// that holds a `:`, such as a folder named after a time.
	pathGoesOn = regexp.MustCompile(`^[0-9]+:[^:\s]*/[^:\s]*:[0-9]+:`)
	folderLine = regexp.MustCompile(`^(.*/)([^/]+)$`)
	// The drawing of `tree` in front of a name; its spaces are partly no-break spaces.
	treeLine = regexp.MustCompile(`^((?:│[\x{a0} ]{3}|    )*)(?:├── |└── )`)
)

// grouped writes the head of each run of two or more lines with the same head once, on a line of
// its own, and their rests under it. It changes no order and loses no text.
func grouped(lines []string, may []bool, re *regexp.Regexp, mark string) []string {
	head := func(i int) []string {
		if i >= len(lines) || !may[i] {
			return nil
		}
		m := re.FindStringSubmatch(lines[i])
		if m != nil && pathGoesOn.MatchString(m[2]) {
			return nil
		}
		return m
	}
	var out []string
	for i := 0; i < len(lines); {
		m := head(i)
		j := i + 1
		for m != nil {
			if n := head(j); n == nil || n[1] != m[1] {
				break
			}
			j++
		}
		if j-i < 2 {
			out = append(out, lines[i])
		} else {
			out = append(out, m[1]+mark)
			for k := i; k < j; k++ {
				out = append(out, "  "+head(k)[2])
			}
		}
		i = j
	}
	return out
}
