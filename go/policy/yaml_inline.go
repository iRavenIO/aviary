package policy

import (
	"bytes"
	"fmt"
	"math"
	"strconv"
	"strings"
	"unicode/utf8"
)

// tag is what a file writes about the type of a value. An anchor counts as written with no name.
type tag struct {
	written bool
	name    string
}

const coreTag = "tag:yaml.org,2002:"

// properties reads the tags and anchors in front of a value. In block style it stops at a line end.
func (r *yamlReader) properties(path Path, flow bool) (t tag, newLine bool, err error) {
	for r.peek(0) == '!' || r.peek(0) == '&' {
		from := r.at
		// A tag in its long form, !<...>, can hold a comma.
		long := r.peek(0) == '!' && r.peek(1) == '<'
		for !endsWord(r.peek(0)) && (long && r.text[r.at] != '>' || !flow || !isBracket(r.peek(0))) {
			r.at++
		}
		word := string(r.text[from:r.at])
		if word[0] == '&' {
			t.written = true
			r.report(Path{}, r.line, "an anchor; write the value out in full")
		} else {
			if t.name != "" {
				return t, false, r.fail("two tags for one value")
			}
			t = tag{written: true, name: word}
			if name, short := strings.CutPrefix(word, "!!"); short {
				t.name = coreTag + name
			} else if name, long := strings.CutPrefix(word, "!<"); long {
				t.name = strings.TrimSuffix(name, ">")
			}
			switch strings.TrimPrefix(t.name, coreTag) {
			case "str", "null", "bool", "int", "float", "seq", "map":
			default:
				r.report(path, r.line, "the tag "+quoted(word)+"; only the tags of the YAML 1.2 core schema are allowed")
				t.name = ""
			}
		}
		ended, err := r.next()
		if err != nil {
			return t, false, err
		}
		if newLine = newLine || ended; newLine && !flow {
			return t, true, nil
		}
	}
	return t, newLine, nil
}

func (r *yamlReader) collectionTag(p place, kind string) {
	if p.tag.name != "" && p.tag.name != coreTag+kind {
		r.report(p.path, r.line, "the tag "+quoted(p.tag.name)+" does not fit the value")
	}
}

// scalar makes the node of a text and reports it when it is no value.
func (r *yamlReader) scalar(path Path, t tag, raw string, plain bool, line int) node {
	v, reason := resolve(raw, plain, t)
	if reason != "" {
		r.report(path, line, reason)
	}
	return node{value: v.at(line), raw: raw, scalar: true, line: line}
}

// tagged gives a node its value, by its tag or without one.
func (r *yamlReader) tagged(path Path, t tag, n node) node {
	if n.scalar {
		return r.scalar(path, t, n.raw, n.value.kind == Null, n.line)
	}
	kind := "seq"
	if n.value.kind == Map {
		kind = "map"
	}
	r.collectionTag(place{path: path, tag: t}, kind)
	return n
}

// inline reads one scalar or one value in brackets, without its tag. A plain scalar comes back as null
// with its text in raw; one in quotes as a text.
func (r *yamlReader) inline(path Path, depth, indent int, flow bool) (node, error) {
	line := r.line
	made := func(raw string, err error) (node, error) {
		return node{value: textOf(raw), raw: raw, scalar: true, line: line}, err
	}
	switch c := r.peek(0); {
	case c == '[' || c == '{':
		v, err := r.flow(path, depth)
		return node{value: v, line: line}, err
	case c == '"':
		return made(r.doubleQuoted())
	case c == '\'':
		return made(r.singleQuoted())
	case (c == '|' || c == '>') && !flow:
		return made(r.blockText(indent, c == '>'))
	case c == '*':
		for !endsWord(r.peek(0)) && !(flow && isBracket(r.peek(0))) {
			r.at++
		}
		r.report(Path{}, line, "an alias; write the value out in full")
		return made("", nil)
	case !r.startsPlain(flow):
		return node{}, r.fail("the character " + quoted(string(rune(c))) + " cannot begin a value; put the text in quotes")
	}
	raw, err := r.plainScalar(indent, flow)
	return node{value: Value{kind: Null}, raw: raw, scalar: true, line: line}, err
}

func (r *yamlReader) startsPlain(flow bool) bool {
	c, after := r.peek(0), r.peek(1)
	switch {
	// libyaml, which reads a policy on a Mac, takes ? and : in brackets for marks even in front of a text.
	case (c == '?' || c == ':') && flow:
		return false
	case c == '-' || c == '?' || c == ':':
		return !endsWord(after) && !(flow && isBracket(after))
	}
	return c != 0 && !strings.ContainsRune(",[]{}#&*!|>'\"%@`", rune(c))
}

// plainScalar reads a text without quotes, over as many lines as it has.
func (r *yamlReader) plainScalar(indent int, flow bool) (string, error) {
	var out []byte
	for first := true; ; first = false {
		from, end := r.at, r.at
		var c byte
		for {
			c = r.peek(0)
			if c == 0 || c == '\n' || flow && isBracket(c) ||
				c == ':' && (endsWord(r.peek(1)) || flow && (isBracket(r.peek(1)) || r.peek(1) == '?')) ||
				c == '#' && r.at > from && isBlank(r.text[r.at-1]) {
				break
			}
			r.at++
			if !isBlank(c) {
				end = r.at
			}
		}
		out = append(out, r.text[from:end]...)
		if c == ':' && flow && !endsWord(r.peek(1)) {
			return "", r.fail("no blank behind a colon in brackets")
		}
		if c == ':' && !first {
			return "", r.fail("a key that goes over more than one line")
		}
		r.at = end
		stop := *r
		r.blanks()
		if r.peek(0) != '\n' {
			*r = stop
			return string(out), nil
		}
		breaks := r.breaks()
		goesOn := r.peek(0) != 0 && r.peek(0) != '#' && !r.marker()
		if flow {
			goesOn = goesOn && !isBracket(r.peek(0)) && !(r.peek(0) == ':' && (endsWord(r.peek(1)) || isBracket(r.peek(1))))
		} else {
			line := r.text[r.start:r.at]
			goesOn = goesOn && len(line)-len(bytes.TrimLeft(line, " ")) >= indent
		}
		if !goesOn {
			*r = stop
			return string(out), nil
		}
		out = appendBreaks(out, breaks)
	}
}

// breaks goes over line ends and the blanks around them, to the first line with a text, and counts the
// line ends. It stops at a line that begins or ends a document.
func (r *yamlReader) breaks() int {
	count := 0
	for r.peek(0) == '\n' {
		r.newLine()
		count++
		if r.marker() {
			break
		}
		r.blanks()
	}
	return count
}

// appendBreaks folds: one line end is a blank, and each further one is itself.
func appendBreaks(out []byte, breaks int) []byte {
	if breaks == 1 {
		return append(out, ' ')
	}
	return append(out, bytes.Repeat([]byte("\n"), breaks-1)...)
}

func (r *yamlReader) singleQuoted() (string, error) {
	var out []byte
	r.at++
	for {
		switch c := r.peek(0); {
		case c == 0:
			return "", r.fail("a quote that never closes")
		case c == '\'' && r.peek(1) == '\'':
			out = append(out, '\'')
			r.at += 2
		case c == '\'':
			r.at++
			return string(out), nil
		case c == '\n':
			var err error
			if out, err = r.foldQuoted(out, 0); err != nil {
				return "", err
			}
		default:
			out = append(out, c)
			r.at++
		}
	}
}

// foldQuoted goes over a line end inside quotes. The blanks around it are no text, but for the first
// keep bytes, which an escape made.
func (r *yamlReader) foldQuoted(out []byte, keep int) ([]byte, error) {
	for len(out) > keep && isBlank(out[len(out)-1]) {
		out = out[:len(out)-1]
	}
	breaks := r.breaks()
	if r.marker() {
		return nil, r.fail("a quote that is open at the end of the document")
	}
	return appendBreaks(out, breaks), nil
}

func (r *yamlReader) doubleQuoted() (string, error) {
	var out []byte
	keep := 0
	r.at++
	for {
		switch c := r.peek(0); {
		case c == 0:
			return "", r.fail("a quote that never closes")
		case c == '"':
			r.at++
			return string(out), nil
		case c == '\n':
			var err error
			if out, err = r.foldQuoted(out, keep); err != nil {
				return "", err
			}
		case c == '\\' && r.peek(1) == '\n':
			r.at++
			out = append(out, bytes.Repeat([]byte("\n"), r.breaks()-1)...)
			if r.marker() {
				return "", r.fail("a quote that is open at the end of the document")
			}
			keep = len(out)
		case c == '\\':
			char, err := r.escape()
			if err != nil {
				return "", err
			}
			out = utf8.AppendRune(out, char)
			keep = len(out)
		default:
			out = append(out, c)
			r.at++
		}
	}
}

var escapes = map[byte]rune{
	'0': 0, 'a': 7, 'b': 8, 't': 9, '\t': 9, 'n': 10, 'v': 11, 'f': 12, 'r': 13, 'e': 27, ' ': ' ',
	'"': '"', '/': '/', '\\': '\\', 'N': 0x85, '_': 0xA0, 'L': 0x2028, 'P': 0x2029,
}

func (r *yamlReader) escape() (rune, error) {
	c := r.peek(1)
	digits := map[byte]int{'x': 2, 'u': 4, 'U': 8}[c]
	if digits == 0 {
		char, known := escapes[c]
		if !known {
			return 0, r.fail("an unknown escape in double quotes")
		}
		r.at += 2
		return char, nil
	}
	from := r.at + 2
	r.at = min(from+digits, len(r.text))
	code, err := strconv.ParseUint(string(r.text[from:r.at]), 16, 32)
	if err != nil || r.at-from != digits || code > utf8.MaxRune || !utf8.ValidRune(rune(code)) {
		return 0, r.fail("an escape that names no character")
	}
	return rune(code), nil
}

// flow reads a list or a map in brackets.
func (r *yamlReader) flow(path Path, depth int) (Value, error) {
	if err := r.deeper(depth); err != nil {
		return Value{}, err
	}
	line, isMap := r.line, r.peek(0) == '{'
	end := byte(']')
	if isMap {
		end = '}'
	}
	var items []Value
	made := newMap(r, path, line)
	r.at++
	for {
		if err := r.flowNext(); err != nil {
			return Value{}, err
		}
		if r.peek(0) == end {
			r.at++
			if isMap {
				return made.done(), nil
			}
			return listOf(items).at(line), nil
		}
		if isMap {
			if _, err := r.pair(made, path, depth, false); err != nil {
				return Value{}, err
			}
		} else {
			item, err := r.flowItem(path.Index(len(items)), depth+1)
			if err != nil {
				return Value{}, err
			}
			items = append(items, item)
		}
		if err := r.flowNext(); err != nil {
			return Value{}, err
		}
		if r.peek(0) == ',' {
			r.at++
		} else if r.peek(0) != end {
			return Value{}, r.fail("no comma between two entries in brackets")
		}
	}
}

func (r *yamlReader) flowNext() error {
	_, err := r.next()
	if err == nil && r.done() {
		return r.fail("a bracket that never closes")
	}
	return err
}

// flowItem reads an entry of a list in brackets. A key with its value there is a map of one member.
func (r *yamlReader) flowItem(path Path, depth int) (Value, error) {
	made := newMap(r, path, r.line)
	single, err := r.pair(made, path, depth, true)
	if err != nil || single.kind != Absent {
		return single, err
	}
	return made.done(), r.deeper(depth)
}

// pair reads a key with its value into made. In a list, a value that is no key comes back alone.
func (r *yamlReader) pair(made *mapMaker, path Path, depth int, inList bool) (Value, error) {
	explicit := r.peek(0) == '?' && endsWord(r.peek(1))
	if explicit {
		r.at++
		if err := r.flowNext(); err != nil {
			return Value{}, err
		}
	}
	from, line := r.at, r.line
	own, newLine, err := r.properties(path, true)
	if err != nil {
		return Value{}, err
	}
	var got node
	if own.written && (r.peek(0) == ',' || r.peek(0) == ']' || r.peek(0) == '}') {
		got = node{value: Value{kind: Null}, scalar: true, line: line}
	} else if got, err = r.inline(path, depth, 0, true); err != nil {
		return Value{}, err
	}
	size := utf8.RuneCount(r.text[from:r.at])
	oneLine := r.line == line && !newLine
	if err := r.flowNext(); err != nil {
		return Value{}, err
	}
	quotedKey := !got.scalar || got.value.kind == Text
	hasValue := r.peek(0) == ':' && (quotedKey || endsWord(r.peek(1)) || isBracket(r.peek(1)))
	switch {
	case !hasValue && inList && !explicit:
		return r.tagged(path, own, got).value, nil
	case hasValue && (!oneLine || r.line != line):
		return Value{}, r.fail("a key that goes over more than one line")
	case size > maxKey:
		return Value{}, r.fail(fmt.Sprintf("a key of more than %d characters", maxKey))
	}
	member := made.key(blockKey{node: got, tag: own})
	value := Value{kind: Null}.at(line)
	if hasValue {
		r.at++
		if value, err = r.flowValue(member, depth+1); err != nil {
			return Value{}, err
		}
	}
	made.value(value)
	return Value{}, nil
}

func (r *yamlReader) flowValue(path Path, depth int) (Value, error) {
	if err := r.flowNext(); err != nil {
		return Value{}, err
	}
	empty := func() bool { c := r.peek(0); return c == ',' || c == ']' || c == '}' }
	line := r.line
	if empty() {
		return Value{kind: Null}.at(line), nil
	}
	own, _, err := r.properties(path, true)
	if err != nil {
		return Value{}, err
	}
	if empty() {
		return r.scalar(path, own, "", true, line).value, nil
	}
	got, err := r.inline(path, depth, 0, true)
	if err != nil {
		return Value{}, err
	}
	return r.tagged(path, own, got).value, nil
}

// blockText reads the lines behind | or >. It stops at the beginning of the first line behind them.
func (r *yamlReader) blockText(indent int, folded bool) (string, error) {
	r.at++
	chomp, content := byte(0), -1
	for range 2 {
		switch c := r.peek(0); {
		case (c == '+' || c == '-') && chomp == 0:
			chomp = c
			r.at++
		case c >= '1' && c <= '9' && content < 0:
			content = max(indent-1, 0) + int(c-'0')
			r.at++
		}
	}
	if !endsWord(r.peek(0)) {
		return "", r.fail("a wrong mark behind | or >")
	}
	if newLine, err := r.next1(); err != nil || !newLine {
		return "", err
	}
	var out []byte
	pending, widest := 0, 0
	hasText, wasIndented := false, false
	for r.peek(0) != 0 && !r.marker() {
		spaces := 0
		for r.peek(spaces) == ' ' && (content < 0 || spaces < content) {
			spaces++
		}
		if c := r.peek(spaces); c == '\n' {
			widest = max(widest, spaces)
			pending++
			r.at += spaces
			r.newLine()
			continue
		} else if c == 0 {
			break
		}
		if content < 0 {
			// Readers differ about a text at the first column, which only a file without a map can have.
			if spaces == 0 && indent == 0 {
				return "", r.fail("a text behind | or > without indentation")
			}
			if spaces < indent {
				break
			}
			if widest > spaces {
				return "", r.fail("an empty line with more blanks than the text below it")
			}
			content = spaces
		}
		if spaces < content {
			break
		}
		r.at += spaces
		text, _, _ := bytes.Cut(r.text[r.at:], []byte("\n"))
		isIndented := isBlank(text[0])
		if folded && hasText && !wasIndented && !isIndented {
			out = appendBreaks(out, pending)
		} else {
			out = append(out, bytes.Repeat([]byte("\n"), pending)...)
		}
		out = append(out, text...)
		hasText, wasIndented, pending = true, isIndented, 0
		if r.at += len(text); r.peek(0) == '\n' {
			r.newLine()
			pending = 1
		}
	}
	if chomp == '+' || chomp == 0 && hasText && pending > 0 {
		if chomp == 0 {
			pending = 1
		}
		out = append(out, bytes.Repeat([]byte("\n"), pending)...)
	}
	return string(out), nil
}

// next1 goes to the beginning of the next line, over blanks and a comment.
func (r *yamlReader) next1() (newLine bool, err error) {
	from := r.at
	r.blanks()
	if r.peek(0) == '#' && r.at > from {
		for r.peek(0) != 0 && r.peek(0) != '\n' {
			r.at++
		}
	}
	switch r.peek(0) {
	case 0:
		return false, nil
	case '\n':
		r.newLine()
		return true, nil
	}
	return false, r.fail("text behind | or > on the same line")
}

// resolve gives the value of a scalar: by its tag, by the core schema when it is plain, else the text.
// The reason is not empty when it has none.
func resolve(raw string, plain bool, t tag) (Value, string) {
	if t.name == coreTag+"str" || !plain && t.name == "" {
		return textOf(raw), ""
	}
	v, reason := resolvePlain(raw)
	if t.name == "" {
		return v, reason
	}
	fits := false
	switch strings.TrimPrefix(t.name, coreTag) {
	case "null":
		fits = v.kind == Null
	case "bool":
		fits = v.kind == Bool
	case "int":
		fits = v.kind == Number && isWhole(raw)
	case "float":
		fits = v.kind == Number
	}
	if reason == "" && !fits {
		return Value{kind: Null}, "the tag " + quoted(t.name) + " does not fit the value " + quoted(raw)
	}
	return v, reason
}

func resolvePlain(raw string) (Value, string) {
	switch raw {
	case "", "~", "null", "Null", "NULL":
		return Value{kind: Null}, ""
	case "true", "True", "TRUE":
		return boolOf(true), ""
	case "false", "False", "FALSE":
		return boolOf(false), ""
	case ".nan", ".NaN", ".NAN":
		return Value{kind: Null}, quoted(raw) + " is no number that can be compared"
	}
	digits := strings.TrimLeft(raw, "+-")
	signed := len(raw) - len(digits)
	switch {
	case signed > 1:
		return textOf(raw), ""
	case digits == ".inf" || digits == ".Inf" || digits == ".INF":
		return Value{kind: Null}, tooLarge(raw)
	case isWhole(raw):
		base := 10
		switch {
		case strings.HasPrefix(raw, "0o"):
			base, digits = 8, raw[2:]
		case strings.HasPrefix(raw, "0x"):
			base, digits = 16, raw[2:]
		}
		number, err := strconv.ParseUint(digits, base, 64)
		if err != nil || number > maxNumber {
			return Value{kind: Null}, tooLarge(raw)
		}
		if raw[0] == '-' {
			return numberOf(-float64(number)), ""
		}
		return numberOf(float64(number)), ""
	case isFloat(digits):
		number, err := strconv.ParseFloat(raw, 64)
		if err != nil || math.Abs(number) > maxNumber {
			return Value{kind: Null}, tooLarge(raw)
		}
		return numberOf(number), ""
	}
	return textOf(raw), ""
}

// Whether .inf and .nan are numbers of a policy. They are refused, because a range with
// one of them limits nothing.
func tooLarge(raw string) string {
	return "the number " + quoted(raw) + " is out of range; use one from -2^53 to 2^53, or put a text in quotes"
}

func onlyOf(text, set string) bool { return text != "" && strings.Trim(text, set) == "" }

// isWhole knows the three forms of a whole number: 12, 0o14 and 0xC. Only the first takes a sign.
func isWhole(raw string) bool {
	const decimal = "0123456789"
	if rest, ok := strings.CutPrefix(raw, "0o"); ok {
		return onlyOf(rest, "01234567")
	}
	if rest, ok := strings.CutPrefix(raw, "0x"); ok {
		return onlyOf(rest, decimal+"abcdefABCDEF")
	}
	if raw != "" && (raw[0] == '-' || raw[0] == '+') {
		raw = raw[1:]
	}
	return onlyOf(raw, decimal)
}

// isFloat knows a number without its sign: 1.5, 1., .5, 1e3.
func isFloat(text string) bool {
	number, exponent := text, "0"
	if at := strings.IndexAny(text, "eE"); at >= 0 {
		number, exponent = text[:at], text[at+1:]
		if exponent != "" && (exponent[0] == '-' || exponent[0] == '+') {
			exponent = exponent[1:]
		}
	}
	whole, fraction, _ := strings.Cut(number, ".")
	const decimal = "0123456789"
	return onlyOf(whole+fraction, decimal) && onlyOf(exponent, decimal)
}
