package policy

import (
	"bytes"
	"errors"
	"fmt"
	"regexp"
	"unicode/utf8"
)

const (
	// MaxFile is the most bytes of a policy or of a settings file.
	MaxFile = 1 << 20
	// MaxDepth is how deep lists and maps may be nested. The outer one is level 1.
	MaxDepth = 64
	// maxKey is the most characters of a key, a limit of YAML itself.
	maxKey = 1024
)

// readYAML reads one YAML 1.2 document in the core schema, as section 2 of the contract limits it. The
// error is an [InvalidError] of the step yaml.
//
// Where the text has two readings in the YAML programs of today, it is refused: a line end that is no
// line end for all of them (U+0085, U+2028, U+2029), a tab in the indentation, a directive.
func readYAML(file []byte) (Value, error) {
	r := yamlReader{line: 1}
	var v Value
	if r.take(file) == nil {
		var err error
		if v, err = r.document(); err != nil && len(r.faults) == 0 {
			_ = r.fail("the text is not YAML")
		}
	}
	return v, invalid(StepYAML, r.faults)
}

// yamlReader stands at one byte of the text. The text ends with no mark; peek gives 0 there, which no
// text holds.
type yamlReader struct {
	text   []byte
	at     int
	line   int
	start  int // where the line begins
	faults []Fault
}

// errStop ends the reading. The fault that caused it is in the list already.
var errStop = errors.New("the reading stopped")

func (r *yamlReader) report(path Path, line int, reason string) {
	r.faults = append(r.faults, Fault{Path: path, Line: line, Reason: reason})
}

func (r *yamlReader) fail(reason string) error {
	r.report(Path{}, r.line, reason)
	return errStop
}

// take checks the bytes and keeps them with one kind of line end.
func (r *yamlReader) take(file []byte) error {
	if len(file) > MaxFile {
		r.line = 0
		return r.fail(fmt.Sprintf("the file has %d bytes; at most %d are allowed", len(file), MaxFile))
	}
	file = bytes.TrimPrefix(file, []byte("\ufeff"))
	for i := 0; i < len(file); {
		c, size := rune(file[i]), 1
		if c >= utf8.RuneSelf {
			c, size = utf8.DecodeRune(file[i:])
		}
		switch {
		case c == utf8.RuneError && size == 1:
			return r.fail("the text is not UTF-8")
		case c == '\n':
			r.line++
		case c == '\r' && (i+1 == len(file) || file[i+1] != '\n'):
			r.line++
		case c == 0x85 || c == 0x2028 || c == 0x2029:
			return r.fail(fmt.Sprintf("the line end U+%04X; write \\n, or an escape in double quotes", c))
		case c < 0x20 && c != '\t' && c != '\r' || c >= 0x7F && c < 0xA0 || c == 0xFEFF || c == 0xFFFE || c == 0xFFFF:
			return r.fail(fmt.Sprintf("the character U+%04X; write an escape in double quotes", c))
		}
		i += size
	}
	r.line = 1
	if bytes.IndexByte(file, '\r') >= 0 {
		file = bytes.ReplaceAll(file, []byte("\r\n"), []byte("\n"))
		file = bytes.ReplaceAll(file, []byte("\r"), []byte("\n"))
	}
	r.text = file
	return nil
}

func (r *yamlReader) peek(ahead int) byte {
	if r.at+ahead < len(r.text) {
		return r.text[r.at+ahead]
	}
	return 0
}

func (r *yamlReader) column() int { return r.at - r.start }

func (r *yamlReader) newLine() {
	r.at++
	r.line++
	r.start = r.at
}

func isBlank(c byte) bool   { return c == ' ' || c == '\t' }
func endsWord(c byte) bool  { return c == 0 || c == '\n' || isBlank(c) }
func isBracket(c byte) bool { return c == ',' || c == '[' || c == ']' || c == '{' || c == '}' }

// marker is true at a line that begins or ends a document.
func (r *yamlReader) marker() bool {
	if r.at != r.start || r.at+3 > len(r.text) {
		return false
	}
	word := string(r.text[r.at : r.at+3])
	return (word == "---" || word == "...") && endsWord(r.peek(3))
}

func (r *yamlReader) done() bool { return r.peek(0) == 0 || r.marker() }

func (r *yamlReader) blanks() {
	for isBlank(r.peek(0)) {
		r.at++
	}
}

// next goes over blanks, comments and line ends to the next token, and says whether a line ended.
func (r *yamlReader) next() (newLine bool, err error) {
	for {
		from := r.at
		r.blanks()
		if r.peek(0) == '#' {
			if r.at == from && r.at != r.start {
				return false, r.fail("a # right behind a value; put a blank in front of a comment")
			}
			for r.peek(0) != 0 && r.peek(0) != '\n' {
				r.at++
			}
		}
		if r.peek(0) != '\n' {
			return newLine, nil
		}
		r.newLine()
		newLine = true
		if r.marker() {
			return true, nil
		}
	}
}

// indented refuses a tab in front of a token that begins a line, or a list or a map.
func (r *yamlReader) indented() error {
	if bytes.IndexByte(r.text[r.start:r.at], '\t') >= 0 {
		return r.fail("a tab in the indentation; use blanks")
	}
	return nil
}

var versionLine = regexp.MustCompile(`^%YAML[ \t]+1\.2[ \t]*(#.*)?$`)

// document reads the whole text.
func (r *yamlReader) document() (Value, error) {
	if _, err := r.next(); err != nil {
		return Value{}, err
	}
	directives := 0
	for r.peek(0) == '%' && r.at == r.start {
		line, _, _ := bytes.Cut(r.text[r.at:], []byte("\n"))
		if directives++; directives > 1 || !versionLine.Match(line) {
			return Value{}, r.fail("a directive other than %YAML 1.2")
		}
		r.at += len(line)
		if _, err := r.next(); err != nil {
			return Value{}, err
		}
	}
	sameLine := false
	if r.marker() && r.peek(0) == '-' {
		r.at += 3
		newLine, err := r.next()
		if err != nil {
			return Value{}, err
		}
		sameLine = !newLine
	} else if directives > 0 {
		return Value{}, r.fail("a directive without a line --- behind it")
	}
	root := Value{kind: Null}
	if !r.done() {
		n, err := r.node(place{listAt: -1, sameLine: sameLine})
		if err != nil {
			return Value{}, err
		}
		root = n.value
	}
	return root, r.end()
}

// end checks that nothing stands behind the document.
func (r *yamlReader) end() error {
	for r.peek(0) == '.' && r.marker() {
		r.at += 3
		newLine, err := r.next()
		if err != nil {
			return err
		}
		if !newLine && r.peek(0) != 0 {
			return r.fail("text behind the end of the document")
		}
	}
	switch {
	case r.peek(0) == 0:
		return nil
	case r.marker():
		return r.fail("more than one document")
	}
	return r.fail("text behind the end of the document")
}

// place is where a node of block style stands.
type place struct {
	path Path
	// depth is the number of lists and maps around it.
	depth int
	// indent is the least column of the node.
	indent int
	// listAt is the one column in front of indent where a list may stand, the one of the map it is a
	// value of, or -1.
	listAt int
	// sameLine: the node stands behind the key of a map, so it cannot begin a list or a map.
	sameLine bool
	// tag was written on a line above.
	tag tag
}

// node is what was read, with the text of a scalar.
type node struct {
	value  Value
	raw    string
	scalar bool
	line   int
}

// fits says whether the token on a new line belongs to the place.
func (r *yamlReader) fits(p place) bool {
	return !r.done() && (r.column() >= p.indent || r.column() == p.listAt && r.dash())
}

func (r *yamlReader) dash() bool { return r.peek(0) == '-' && endsWord(r.peek(1)) }

// node reads the node at the token and goes to the token behind it, which stands on a new line.
func (r *yamlReader) node(p place) (node, error) {
	first := r.column()
	if r.at != r.start {
		// Blanks and marks of a list or a map may stand in front. A tab among them has no width.
		if lead := bytes.TrimLeft(r.text[r.start:r.at], " \t"); len(lead) == 0 {
			if err := r.indented(); err != nil {
				return node{}, err
			}
		}
	}
	own, newLine, err := r.properties(p.path, false)
	if err != nil {
		return node{}, err
	}
	if own.written && (newLine || r.peek(0) == 0) {
		if p.tag.written {
			return node{}, r.fail("two tags for one value")
		}
		if !r.fits(p) {
			return r.scalar(p.path, own, "", true, r.line), nil
		}
		if err := r.indented(); err != nil {
			return node{}, err
		}
		p.tag, p.sameLine = own, false
		return r.node(p)
	}
	collection := r.dash() || r.peek(0) == '?' && endsWord(r.peek(1))
	if collection && (own.written || p.sameLine) {
		return node{}, r.fail("a list or a map that begins behind a key or a tag; begin it on a new line")
	}
	if r.dash() {
		v, err := r.list(first, p)
		return node{value: v}, err
	}
	if collection {
		v, err := r.blockMap(first, p, nil)
		return node{value: v}, err
	}
	line := r.line
	from := r.at
	got, err := r.inline(p.path, p.depth, p.indent, false)
	if err != nil {
		return node{}, err
	}
	if r.colon() {
		switch {
		case p.sameLine:
			return node{}, r.fail("a second key on one line")
		case r.line != line:
			return node{}, r.fail("a key that goes over more than one line")
		}
		key := blockKey{node: got, tag: own, size: utf8.RuneCount(r.text[from:r.at])}
		v, err := r.blockMap(first, p, &key)
		return node{value: v}, err
	}
	if own.written && p.tag.written {
		return node{}, r.fail("two tags for one value")
	}
	if !own.written {
		own = p.tag
	}
	got = r.tagged(p.path, own, got)
	return got, r.lineEnd()
}

// colon goes over blanks and says whether a colon stands there that ends a key.
func (r *yamlReader) colon() bool {
	at := r.at
	r.blanks()
	if r.peek(0) == ':' && endsWord(r.peek(1)) {
		return true
	}
	r.at = at
	return false
}

// lineEnd goes to the next token, which may not stand on this line.
func (r *yamlReader) lineEnd() error {
	if r.at == r.start && r.at > 0 {
		// Behind the lines of a block text.
		if !r.marker() {
			_, err := r.next()
			return err
		}
		return nil
	}
	newLine, err := r.next()
	if err == nil && !newLine && r.peek(0) != 0 {
		return r.fail("text behind a value on the same line")
	}
	return err
}

func (r *yamlReader) deeper(depth int) error {
	if depth >= MaxDepth {
		return r.fail(fmt.Sprintf("more than %d levels of lists and maps", MaxDepth))
	}
	return nil
}

func (r *yamlReader) list(column int, p place) (Value, error) {
	if err := errors.Join(r.deeper(p.depth), r.indented()); err != nil {
		return Value{}, errStop
	}
	r.collectionTag(p, "seq")
	line := r.line
	var items []Value
	for {
		r.at++
		item, err := r.valueOf(place{
			path: p.path.Index(len(items)), depth: p.depth + 1, indent: column + 1, listAt: -1,
		})
		if err != nil {
			return Value{}, err
		}
		items = append(items, item)
		if r.done() || r.column() < column || r.column() == column && !r.dash() {
			return listOf(items).at(line), nil
		}
		if r.column() > column {
			return Value{}, r.fail("an entry of a list at another column than the first one")
		}
		if err := r.indented(); err != nil {
			return Value{}, err
		}
	}
}

// valueOf reads the value behind the mark of an entry or behind the colon of a key. Nothing there is
// null.
func (r *yamlReader) valueOf(p place) (Value, error) {
	line := r.line
	newLine, err := r.next()
	if err != nil {
		return Value{}, err
	}
	if r.peek(0) == 0 || newLine && !r.fits(p) {
		return Value{kind: Null}.at(line), nil
	}
	if newLine {
		p.sameLine = false
	}
	n, err := r.node(p)
	return n.value, err
}

// blockKey is a key that was read already, up to its colon.
type blockKey struct {
	node node
	tag  tag
	size int
}

func (r *yamlReader) blockMap(column int, p place, key *blockKey) (Value, error) {
	if err := errors.Join(r.deeper(p.depth), r.indented()); err != nil {
		return Value{}, errStop
	}
	r.collectionTag(p, "map")
	made := newMap(r, p.path, r.line)
	for {
		explicit := key == nil && r.peek(0) == '?' && endsWord(r.peek(1))
		var err error
		switch {
		case explicit:
			key, err = r.explicitKey(column, p)
		case key == nil:
			key, err = r.implicitKey(column, p)
		}
		if err != nil {
			return Value{}, err
		}
		if key.size > maxKey {
			return Value{}, r.fail(fmt.Sprintf("a key of more than %d characters", maxKey))
		}
		path := made.key(*key)
		value := Value{kind: Null}.at(r.line)
		if !explicit || !r.done() && r.column() == column && r.peek(0) == ':' && endsWord(r.peek(1)) {
			r.at++
			value, err = r.valueOf(place{
				path: path, depth: p.depth + 1, indent: column + 1, listAt: column, sameLine: !explicit,
			})
			if err != nil {
				return Value{}, err
			}
		}
		made.value(value)
		key = nil
		if r.done() || r.column() < column {
			return made.done(), nil
		}
		if r.column() > column || r.dash() {
			return Value{}, r.fail("a line that stands at no column of a map or a list around it")
		}
		if err := r.indented(); err != nil {
			return Value{}, err
		}
	}
}

func (r *yamlReader) implicitKey(column int, p place) (*blockKey, error) {
	from, line := r.at, r.line
	own, newLine, err := r.properties(p.path, false)
	if err != nil {
		return nil, err
	}
	if newLine || r.peek(0) == 0 {
		return nil, r.fail("a tag without a key")
	}
	got, err := r.inline(p.path, p.depth+1, column+1, false)
	if err != nil {
		return nil, err
	}
	if !r.colon() || r.line != line {
		return nil, r.fail("a line in a map without a key and a colon")
	}
	return &blockKey{node: got, tag: own, size: utf8.RuneCount(r.text[from:r.at])}, nil
}

// explicitKey reads a key behind a question mark.
func (r *yamlReader) explicitKey(column int, p place) (*blockKey, error) {
	r.at++
	newLine, err := r.next()
	if err != nil {
		return nil, err
	}
	if r.done() || newLine && r.column() <= column {
		return nil, r.fail("a ? without a key")
	}
	got, err := r.node(place{path: p.path, depth: p.depth + 1, indent: column + 1, listAt: -1})
	return &blockKey{node: got, size: utf8.RuneCountInString(got.raw)}, err
}

// mapMaker collects the members of a map and reports the faults of its keys.
type mapMaker struct {
	r       *yamlReader
	path    Path
	line    int
	members []Member
	names   map[string]struct{}
	skip    bool
}

func newMap(r *yamlReader, path Path, line int) *mapMaker {
	return &mapMaker{r: r, path: path, line: line}
}

// key takes the next key and gives the path of its value.
func (m *mapMaker) key(k blockKey) Path {
	m.skip = true
	if !k.node.scalar {
		m.r.report(m.path, k.node.line, "a key that is no text")
		return m.path
	}
	if k.tag.written && k.tag.name != "" {
		if _, reason := resolve(k.node.raw, false, k.tag); reason != "" {
			m.r.report(m.path, k.node.line, reason)
			return m.path
		}
	}
	name := normal(k.node.raw)
	if m.names == nil {
		m.names = make(map[string]struct{})
	}
	path := m.path.Key(k.node.raw)
	if _, twice := m.names[name]; twice {
		m.r.report(path, k.node.line, "the key stands twice in one map")
		return path
	}
	m.names[name] = struct{}{}
	m.members = append(m.members, Member{Name: k.node.raw})
	m.skip = false
	return path
}

func (m *mapMaker) value(v Value) {
	if !m.skip {
		m.members[len(m.members)-1].Value = v
	}
}

func (m *mapMaker) done() Value { return mapOf(m.members...).at(m.line) }
