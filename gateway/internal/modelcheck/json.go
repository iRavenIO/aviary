package modelcheck

import (
	"bytes"
	"errors"
	"hash/maphash"
	"unicode/utf8"
)

// kind is the type of a JSON value.
type kind uint8

const (
	kindNull kind = iota
	kindBool
	kindNumber
	kindString
	kindArray
	kindObject
)

func (k kind) String() string {
	switch k {
	case kindNull:
		return "null"
	case kindBool:
		return "boolean"
	case kindNumber:
		return "number"
	case kindString:
		return "string"
	case kindArray:
		return "array"
	default:
		return "object"
	}
}

// parseLimits bounds what the lexer accepts.
type parseLimits struct {
	maxBytes   int
	maxDepth   int
	maxArray   int
	maxMembers int
}

// errDuplicateKey is a parse error that names the key (see fieldName).
type errDuplicateKey struct{ key string }

func (e *errDuplicateKey) Error() string { return "duplicate key" }

var (
	errSyntax    = errors.New("not valid JSON")
	errTooLarge  = errors.New("too large")
	errTooDeep   = errors.New("nested too deep")
	errTooLong   = errors.New("array or object too long")
	errUTF8      = errors.New("invalid UTF-8")
	errSurrogate = errors.New("unpaired surrogate escape")
	errNULKey    = errors.New("NUL in a key")
	errTrailing  = errors.New("data after the JSON value")
)

// lexer reads JSON (RFC 8259) in one pass. It is stricter than
// encoding/json: a duplicate key, invalid UTF-8, an unpaired surrogate
// escape, a NUL in a key and anything after the value are refused, because a
// later parser could read any of them in another way.
//
// The lexer builds no tree. Its memory is the key sets of the open objects
// (one per depth, reused) and nothing else, so a caller that keeps only what
// it needs uses memory in proportion to the body (review B2-1).
type lexer struct {
	data  []byte
	pos   int
	depth int
	lim   parseLimits
	seed  maphash.Seed
	keys  []keySet // index: depth of the object
}

func newLexer(data []byte, lim parseLimits) *lexer {
	return &lexer{data: data, lim: lim, seed: maphash.MakeSeed()}
}

func (l *lexer) skipSpace() {
	for l.pos < len(l.data) {
		switch l.data[l.pos] {
		case ' ', '\t', '\n', '\r':
			l.pos++
		default:
			return
		}
	}
}

// peek skips white space and returns the kind of the next value without
// reading it.
func (l *lexer) peek() (kind, error) {
	l.skipSpace()
	if l.pos >= len(l.data) {
		return 0, errSyntax
	}
	switch c := l.data[l.pos]; {
	case c == '{':
		return kindObject, nil
	case c == '[':
		return kindArray, nil
	case c == '"':
		return kindString, nil
	case c == 't' || c == 'f':
		return kindBool, nil
	case c == 'n':
		return kindNull, nil
	case c == '-' || (c >= '0' && c <= '9'):
		return kindNumber, nil
	default:
		return 0, errSyntax
	}
}

// skip reads and checks one value and keeps nothing of it.
func (l *lexer) skip() error {
	k, err := l.peek()
	if err != nil {
		return err
	}
	switch k {
	case kindObject:
		empty, err := l.openObject()
		for more := !empty; more && err == nil; more, err = l.after(err, '}') {
			if _, err = l.key(); err != nil {
				return err
			}
			if err = l.skip(); err != nil {
				return err
			}
		}
		return err
	case kindArray:
		empty, err := l.openArray()
		i := 0
		for more := !empty; more && err == nil; more, err = l.after(err, ']') {
			if i >= l.lim.maxArray {
				return errTooLong
			}
			i++
			if err = l.skip(); err != nil {
				return err
			}
		}
		return err
	case kindString:
		_, _, _, err := l.str(nil, 0)
		return err
	case kindBool:
		if l.data[l.pos] == 't' {
			return l.literal("true")
		}
		return l.literal("false")
	case kindNull:
		return l.literal("null")
	default:
		return l.number()
	}
}

func (l *lexer) literal(word string) error {
	if len(l.data)-l.pos < len(word) || string(l.data[l.pos:l.pos+len(word)]) != word {
		return errSyntax
	}
	l.pos += len(word)
	return nil
}

func (l *lexer) enter() error {
	l.depth++
	if l.depth > l.lim.maxDepth {
		return errTooDeep
	}
	return nil
}

// openObject reads the { of an object (after peek) and reports whether the
// object is empty. A non-empty object is left open: read members with key
// and a value, then next('}').
func (l *lexer) openObject() (empty bool, err error) {
	if err := l.enter(); err != nil {
		return false, err
	}
	l.pos++ // {
	l.skipSpace()
	if l.pos < len(l.data) && l.data[l.pos] == '}' {
		l.pos++
		l.depth--
		return true, nil
	}
	for len(l.keys) <= l.depth {
		l.keys = append(l.keys, keySet{})
	}
	l.keys[l.depth].reset()
	return false, nil
}

// openArray reads the [ of an array (after peek) and reports whether the
// array is empty. A non-empty array is left open: read items, then
// next(']').
func (l *lexer) openArray() (empty bool, err error) {
	if err := l.enter(); err != nil {
		return false, err
	}
	l.pos++ // [
	l.skipSpace()
	if l.pos < len(l.data) && l.data[l.pos] == ']' {
		l.pos++
		l.depth--
		return true, nil
	}
	return false, nil
}

// next reads the comma or the closing bracket after a member or an item. It
// reports whether another member or item follows.
func (l *lexer) next(closer byte) (more bool, err error) {
	l.skipSpace()
	if l.pos >= len(l.data) {
		return false, errSyntax
	}
	switch l.data[l.pos] {
	case ',':
		l.pos++
		return true, nil
	case closer:
		l.pos++
		l.depth--
		return false, nil
	default:
		return false, errSyntax
	}
}

// after reads what follows a member or an item, unless reading it failed
// (err). It is the post statement of every member and item loop, so an error
// set in the loop body ends the loop with that error.
func (l *lexer) after(err error, closer byte) (more bool, _ error) {
	if err != nil {
		return false, err
	}
	return l.next(closer)
}

// key reads one member name of the open object and the colon after it. It
// refuses a duplicate, a NUL and a member past the limit. The returned bytes
// are the decoded name; they stay valid until the object closes.
func (l *lexer) key() ([]byte, error) {
	l.skipSpace()
	if l.pos >= len(l.data) || l.data[l.pos] != '"' {
		return nil, errSyntax
	}
	ks := &l.keys[l.depth]
	base := len(ks.arena)
	out, esc, start, err := l.str(ks.arena, -1)
	if err != nil {
		return nil, err
	}
	var k []byte
	var e keyEnt
	if esc {
		ks.arena = out
		k = out[base:]
		e = keyEnt{off: int32(base), n: int32(len(k)), arena: true}
	} else {
		k = l.data[start : l.pos-1]
		e = keyEnt{off: int32(start), n: int32(len(k))}
	}
	if bytes.IndexByte(k, 0) >= 0 {
		return nil, errNULKey
	}
	if ks.add(l, k, e) {
		return nil, &errDuplicateKey{key: string(k)}
	}
	if len(ks.ents) > l.lim.maxMembers {
		return nil, errTooLong
	}
	l.skipSpace()
	if l.pos >= len(l.data) || l.data[l.pos] != ':' {
		return nil, errSyntax
	}
	l.pos++
	return k, nil
}

func (l *lexer) number() error {
	d := l.data
	if l.pos < len(d) && d[l.pos] == '-' {
		l.pos++
	}
	switch {
	case l.pos < len(d) && d[l.pos] == '0':
		l.pos++
	case l.pos < len(d) && d[l.pos] >= '1' && d[l.pos] <= '9':
		l.digits()
	default:
		return errSyntax
	}
	if l.pos < len(d) && d[l.pos] == '.' {
		l.pos++
		if l.digits() == 0 {
			return errSyntax
		}
	}
	if l.pos < len(d) && (d[l.pos] == 'e' || d[l.pos] == 'E') {
		l.pos++
		if l.pos < len(d) && (d[l.pos] == '+' || d[l.pos] == '-') {
			l.pos++
		}
		if l.digits() == 0 {
			return errSyntax
		}
	}
	return nil
}

func (l *lexer) digits() int {
	n := 0
	for l.pos < len(l.data) && l.data[l.pos] >= '0' && l.data[l.pos] <= '9' {
		l.pos++
		n++
	}
	return n
}

// str reads a string starting at the opening quote and checks it. A string
// without an escape is not copied: its text is data[start:pos-1] afterwards.
// A string with an escape (esc) has its decoded text appended to dst, at
// most max bytes of it (max < 0: all of it), and the result returned. So a
// caller that needs only a short name keeps only a short prefix, and a long
// text is scanned without a copy.
func (l *lexer) str(dst []byte, max int) (out []byte, esc bool, start int, err error) {
	l.pos++ // opening quote
	start = l.pos
	out = dst
	for l.pos < len(l.data) {
		c := l.data[l.pos]
		switch {
		case c == '"':
			l.pos++
			return out, esc, start, nil
		case c == '\\':
			if !esc {
				out = appendMax(out, l.data[start:l.pos], len(dst), max)
				esc = true
			}
			r, err := l.escape()
			if err != nil {
				return dst, esc, start, err
			}
			var b [utf8.UTFMax]byte
			out = appendMax(out, utf8.AppendRune(b[:0], r), len(dst), max)
		case c < 0x20:
			return dst, esc, start, errSyntax
		case c < utf8.RuneSelf:
			if esc {
				out = appendMax(out, l.data[l.pos:l.pos+1], len(dst), max)
			}
			l.pos++
		default:
			r, size := utf8.DecodeRune(l.data[l.pos:])
			if r == utf8.RuneError && size <= 1 {
				return dst, esc, start, errUTF8
			}
			if esc {
				out = appendMax(out, l.data[l.pos:l.pos+size], len(dst), max)
			}
			l.pos += size
		}
	}
	return dst, esc, start, errSyntax
}

// appendMax appends b to out, keeping at most max bytes after base (max < 0:
// no limit).
func appendMax(out, b []byte, base, max int) []byte {
	if max >= 0 {
		room := base + max - len(out)
		if room <= 0 {
			return out
		}
		if len(b) > room {
			b = b[:room]
		}
	}
	return append(out, b...)
}

// escape reads one escape sequence starting at the backslash. A \u escape for
// a surrogate must be a high surrogate followed by a \u low surrogate.
func (l *lexer) escape() (rune, error) {
	l.pos++ // backslash
	if l.pos >= len(l.data) {
		return 0, errSyntax
	}
	c := l.data[l.pos]
	l.pos++
	switch c {
	case '"', '\\', '/':
		return rune(c), nil
	case 'b':
		return '\b', nil
	case 'f':
		return '\f', nil
	case 'n':
		return '\n', nil
	case 'r':
		return '\r', nil
	case 't':
		return '\t', nil
	case 'u':
		r, err := l.hex4()
		if err != nil {
			return 0, err
		}
		switch {
		case r >= 0xDC00 && r <= 0xDFFF:
			return 0, errSurrogate
		case r >= 0xD800 && r <= 0xDBFF:
			if len(l.data)-l.pos < 2 || l.data[l.pos] != '\\' || l.data[l.pos+1] != 'u' {
				return 0, errSurrogate
			}
			l.pos += 2
			lo, err := l.hex4()
			if err != nil {
				return 0, err
			}
			if lo < 0xDC00 || lo > 0xDFFF {
				return 0, errSurrogate
			}
			return 0x10000 + (r-0xD800)<<10 + (lo - 0xDC00), nil
		}
		return r, nil
	default:
		return 0, errSyntax
	}
}

func (l *lexer) hex4() (rune, error) {
	if len(l.data)-l.pos < 4 {
		return 0, errSyntax
	}
	var r rune
	for i := 0; i < 4; i++ {
		c := l.data[l.pos+i]
		var d byte
		switch {
		case c >= '0' && c <= '9':
			d = c - '0'
		case c >= 'a' && c <= 'f':
			d = c - 'a' + 10
		case c >= 'A' && c <= 'F':
			d = c - 'A' + 10
		default:
			return 0, errSyntax
		}
		r = r<<4 | rune(d)
	}
	l.pos += 4
	return r, nil
}

// keySet holds the member names of one open object for the duplicate check.
// A name without an escape is kept as its place in the body, so it is not
// copied; a name with an escape is decoded into arena. A small object is
// searched in order; a larger one gets an open-addressing hash table with a
// random seed, so crafted names cannot make the search slow. The set is
// reused for the next object at the same depth.
type keySet struct {
	arena []byte
	ents  []keyEnt
	tbl   []int32 // index+1 into ents; 0 is empty
}

type keyEnt struct {
	off, n int32
	arena  bool
}

// linearKeys is the number of names searched in order before a table is
// built.
const linearKeys = 8

func (ks *keySet) reset() {
	ks.arena = ks.arena[:0]
	ks.ents = ks.ents[:0]
	ks.tbl = ks.tbl[:0]
}

func (ks *keySet) bytes(l *lexer, e keyEnt) []byte {
	if e.arena {
		return ks.arena[e.off : e.off+e.n]
	}
	return l.data[e.off : e.off+e.n]
}

// add records k and reports whether it was already in the set.
func (ks *keySet) add(l *lexer, k []byte, e keyEnt) bool {
	if len(ks.tbl) == 0 {
		for _, x := range ks.ents {
			if bytes.Equal(ks.bytes(l, x), k) {
				return true
			}
		}
		ks.ents = append(ks.ents, e)
		if len(ks.ents) > linearKeys {
			ks.rehash(l, 32)
		}
		return false
	}
	mask := uint64(len(ks.tbl) - 1)
	for i := maphash.Bytes(l.seed, k) & mask; ; i = (i + 1) & mask {
		slot := ks.tbl[i]
		if slot == 0 {
			ks.ents = append(ks.ents, e)
			ks.tbl[i] = int32(len(ks.ents))
			break
		}
		if bytes.Equal(ks.bytes(l, ks.ents[slot-1]), k) {
			return true
		}
	}
	if 4*len(ks.ents) > 3*len(ks.tbl) {
		ks.rehash(l, 2*len(ks.tbl))
	}
	return false
}

// rehash rebuilds the table with size slots (a power of two), reusing its
// memory when it is large enough.
func (ks *keySet) rehash(l *lexer, size int) {
	if cap(ks.tbl) >= size {
		ks.tbl = ks.tbl[:size]
		clear(ks.tbl)
	} else {
		ks.tbl = make([]int32, size)
	}
	mask := uint64(size - 1)
	for j, e := range ks.ents {
		i := maphash.Bytes(l.seed, ks.bytes(l, e)) & mask
		for ks.tbl[i] != 0 {
			i = (i + 1) & mask
		}
		ks.tbl[i] = int32(j + 1)
	}
}

// value is one parsed JSON value of a schema file. A number keeps its text.
// Only Load builds values: a schema file is small and comes with the app. A
// request body is never read into values (see CheckBody).
type value struct {
	kind kind
	b    bool
	s    string // a string, or the text of a number
	arr  []value
	obj  []member
}

type member struct {
	key string
	val value
}

// field returns the member named key. Keys are unique: the parser refuses a
// duplicate.
func (v *value) field(key string) (*value, bool) {
	for i := range v.obj {
		if v.obj[i].key == key {
			return &v.obj[i].val, true
		}
	}
	return nil, false
}

// parse reads exactly one JSON value from data into a tree.
func parse(data []byte, lim parseLimits) (value, error) {
	if len(data) > lim.maxBytes {
		return value{}, errTooLarge
	}
	l := newLexer(data, lim)
	v, err := l.tree()
	if err != nil {
		return value{}, err
	}
	l.skipSpace()
	if l.pos != len(l.data) {
		return value{}, errTrailing
	}
	return v, nil
}

func (l *lexer) tree() (value, error) {
	k, err := l.peek()
	if err != nil {
		return value{}, err
	}
	switch k {
	case kindObject:
		v := value{kind: kindObject}
		empty, err := l.openObject()
		for more := !empty; more && err == nil; more, err = l.after(err, '}') {
			var key []byte
			if key, err = l.key(); err != nil {
				return value{}, err
			}
			var val value
			if val, err = l.tree(); err != nil {
				return value{}, err
			}
			v.obj = append(v.obj, member{key: string(key), val: val})
		}
		return v, err
	case kindArray:
		v := value{kind: kindArray}
		empty, err := l.openArray()
		for more := !empty; more && err == nil; more, err = l.after(err, ']') {
			if len(v.arr) >= l.lim.maxArray {
				return value{}, errTooLong
			}
			var item value
			if item, err = l.tree(); err != nil {
				return value{}, err
			}
			v.arr = append(v.arr, item)
		}
		return v, err
	case kindString:
		out, esc, start, err := l.str(nil, -1)
		if err != nil {
			return value{}, err
		}
		if !esc {
			out = l.data[start : l.pos-1]
		}
		return value{kind: kindString, s: string(out)}, nil
	case kindBool:
		if l.data[l.pos] == 't' {
			return value{kind: kindBool, b: true}, l.literal("true")
		}
		return value{kind: kindBool}, l.literal("false")
	case kindNull:
		return value{kind: kindNull}, l.literal("null")
	default:
		start := l.pos
		if err := l.number(); err != nil {
			return value{}, err
		}
		return value{kind: kindNumber, s: string(l.data[start:l.pos])}, nil
	}
}
