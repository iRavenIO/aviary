// Package streamread holds the bounded readers the model decoders share: a
// strict one-pass JSON lexer and a server-sent events line reader. Every
// byte they read is untrusted. Each decoder passes its own limits.
package streamread

import (
	"errors"
	"unicode/utf8"
)

// The lexer reads strict JSON (RFC 8259) from a byte slice in one pass. It
// refuses invalid UTF-8, a lone surrogate escape, a control character in a
// string, a duplicate key in any object, nesting over Limits.MaxDepth and
// anything after the value. It builds no tree: a caller asks for the next
// value.
var (
	ErrSyntax = errors.New("invalid JSON")
	ErrUTF8   = errors.New("invalid UTF-8")
	ErrDepth  = errors.New("JSON nested too deep")
	ErrDup    = errors.New("duplicate key")
	ErrShape  = errors.New("unexpected JSON shape")
)

// Limits are the bounds of one decoder's JSON. Each decoder names its own.
type Limits struct {
	// MaxDepth is the deepest nesting.
	MaxDepth int
	// MaxObjectKeys is the most keys one object may have.
	MaxObjectKeys int
	// MaxKeyBytes is the longest object key kept.
	MaxKeyBytes int
}

// Lexer reads one JSON value. Depth is the nesting the value starts at: a
// caller that reads a span cut out of a larger value sets it, so the bound
// holds over the whole value.
type Lexer struct {
	data  []byte
	pos   int
	Depth int
	lim   Limits
}

// NewLexer returns a lexer over data with the given limits.
func NewLexer(data []byte, lim Limits) *Lexer { return &Lexer{data: data, lim: lim} }

func (l *Lexer) ws() {
	for l.pos < len(l.data) {
		switch l.data[l.pos] {
		case ' ', '\t', '\n', '\r':
			l.pos++
		default:
			return
		}
	}
}

// peek returns the first byte of the next value or token.
func (l *Lexer) Peek() (byte, error) {
	l.ws()
	if l.pos >= len(l.data) {
		return 0, ErrSyntax
	}
	return l.data[l.pos], nil
}

// end checks that only space is left.
func (l *Lexer) End() error {
	l.ws()
	if l.pos != len(l.data) {
		return ErrSyntax
	}
	return nil
}

// raw skips one value, checking it, and returns its bytes.
func (l *Lexer) Raw() ([]byte, error) {
	l.ws()
	start := l.pos
	if err := l.Skip(); err != nil {
		return nil, err
	}
	return l.data[start:l.pos], nil
}

func (l *Lexer) Skip() error {
	c, err := l.Peek()
	if err != nil {
		return err
	}
	switch {
	case c == '{':
		return l.Object(func(string) error { return l.Skip() })
	case c == '[':
		return l.Array(func(int) error { return l.Skip() })
	case c == '"':
		_, _, err := l.Str(0)
		return err
	case c == 't':
		return l.Word("true")
	case c == 'f':
		return l.Word("false")
	case c == 'n':
		return l.Word("null")
	case c == '-' || (c >= '0' && c <= '9'):
		_, err := l.Number()
		return err
	}
	return ErrSyntax
}

func (l *Lexer) Word(w string) error {
	if len(l.data)-l.pos < len(w) || string(l.data[l.pos:l.pos+len(w)]) != w {
		return ErrSyntax
	}
	l.pos += len(w)
	return nil
}

func (l *Lexer) enter() error {
	l.Depth++
	if l.Depth > l.lim.MaxDepth {
		return ErrDepth
	}
	return nil
}

// object reads an object. fn is called with each key and must read exactly
// one value. A repeated key is an error.
func (l *Lexer) Object(fn func(key string) error) error {
	if c, err := l.Peek(); err != nil || c != '{' {
		return ErrShape
	}
	if err := l.enter(); err != nil {
		return err
	}
	l.pos++
	var small [8]string
	seen := small[:0]
	var big map[string]struct{}
	nkeys := 0
	c, err := l.Peek()
	if err != nil {
		return err
	}
	if c == '}' {
		l.pos++
		l.Depth--
		return nil
	}
	for {
		if c, err := l.Peek(); err != nil || c != '"' {
			return ErrSyntax
		}
		kb, cut, err := l.Str(l.lim.MaxKeyBytes)
		if err != nil {
			return err
		}
		key := string(kb)
		if nkeys++; nkeys > l.lim.MaxObjectKeys {
			return ErrShape
		}
		_ = cut // a cut key still counts for duplicates, by its prefix
		if big != nil {
			if _, dup := big[key]; dup {
				return ErrDup
			}
			big[key] = struct{}{}
		} else {
			for _, k := range seen {
				if k == key {
					return ErrDup
				}
			}
			seen = append(seen, key)
			if len(seen) > 8 {
				big = make(map[string]struct{}, 32)
				for _, k := range seen {
					big[k] = struct{}{}
				}
			}
		}
		if c, err := l.Peek(); err != nil || c != ':' {
			return ErrSyntax
		}
		l.pos++
		if err := fn(key); err != nil {
			return err
		}
		c, err := l.Peek()
		if err != nil {
			return err
		}
		l.pos++
		if c == '}' {
			l.Depth--
			return nil
		}
		if c != ',' {
			return ErrSyntax
		}
	}
}

// array reads an array. fn gets the index and must read exactly one value.
func (l *Lexer) Array(fn func(i int) error) error {
	if c, err := l.Peek(); err != nil || c != '[' {
		return ErrShape
	}
	if err := l.enter(); err != nil {
		return err
	}
	l.pos++
	c, err := l.Peek()
	if err != nil {
		return err
	}
	if c == ']' {
		l.pos++
		l.Depth--
		return nil
	}
	for i := 0; ; i++ {
		if err := fn(i); err != nil {
			return err
		}
		c, err := l.Peek()
		if err != nil {
			return err
		}
		l.pos++
		if c == ']' {
			l.Depth--
			return nil
		}
		if c != ',' {
			return ErrSyntax
		}
	}
}

// str reads a string at its opening quote and returns its decoded bytes, at
// most limit of them (0 returns none, below 0 all), cut at a character
// boundary. The whole string is checked either way.
func (l *Lexer) Str(limit int) (out []byte, cut bool, err error) {
	if l.pos >= len(l.data) || l.data[l.pos] != '"' {
		return nil, false, ErrSyntax
	}
	l.pos++
	add := func(b []byte) {
		if cut {
			return
		}
		if limit < 0 {
			out = append(out, b...)
			return
		}
		room := max(limit-len(out), 0)
		if len(b) > room {
			cut = true
			b = b[:room]
			for len(b) > 0 && !utf8.Valid(b) {
				// never keep half a character
				b = b[:len(b)-1]
			}
		}
		out = append(out, b...)
	}
	for l.pos < len(l.data) {
		c := l.data[l.pos]
		switch {
		case c == '"':
			l.pos++
			if cut {
				out = TrimPartial(out)
			}
			return out, cut, nil
		case c == '\\':
			r, err := l.escape()
			if err != nil {
				return nil, false, err
			}
			var b [utf8.UTFMax]byte
			add(utf8.AppendRune(b[:0], r))
		case c < 0x20:
			return nil, false, ErrSyntax
		case c < utf8.RuneSelf:
			start := l.pos
			for l.pos < len(l.data) && l.data[l.pos] >= 0x20 && l.data[l.pos] < utf8.RuneSelf && l.data[l.pos] != '"' && l.data[l.pos] != '\\' {
				l.pos++
			}
			add(l.data[start:l.pos])
		default:
			r, size := utf8.DecodeRune(l.data[l.pos:])
			if r == utf8.RuneError && size <= 1 {
				return nil, false, ErrUTF8
			}
			add(l.data[l.pos : l.pos+size])
			l.pos += size
		}
	}
	return nil, false, ErrSyntax
}

// TrimPartial drops a trailing partial character.
func TrimPartial(b []byte) []byte {
	for len(b) > 0 && !utf8.Valid(b) {
		b = b[:len(b)-1]
	}
	return b
}

// escape reads one escape starting at the backslash.
func (l *Lexer) escape() (rune, error) {
	l.pos++
	if l.pos >= len(l.data) {
		return 0, ErrSyntax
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
		case r >= 0xD800 && r < 0xDC00:
			if len(l.data)-l.pos < 2 || l.data[l.pos] != '\\' || l.data[l.pos+1] != 'u' {
				return 0, ErrSyntax
			}
			l.pos += 2
			lo, err := l.hex4()
			if err != nil || lo < 0xDC00 || lo > 0xDFFF {
				return 0, ErrSyntax
			}
			return 0x10000 + (r-0xD800)<<10 + (lo - 0xDC00), nil
		case r >= 0xDC00 && r <= 0xDFFF:
			return 0, ErrSyntax
		}
		return r, nil
	}
	return 0, ErrSyntax
}

func (l *Lexer) hex4() (rune, error) {
	if len(l.data)-l.pos < 4 {
		return 0, ErrSyntax
	}
	var r rune
	for i := 0; i < 4; i++ {
		c := l.data[l.pos+i]
		switch {
		case c >= '0' && c <= '9':
			r = r<<4 | rune(c-'0')
		case c >= 'a' && c <= 'f':
			r = r<<4 | rune(c-'a'+10)
		case c >= 'A' && c <= 'F':
			r = r<<4 | rune(c-'A'+10)
		default:
			return 0, ErrSyntax
		}
	}
	l.pos += 4
	return r, nil
}

// number reads a number and returns its bytes.
func (l *Lexer) Number() ([]byte, error) {
	start := l.pos
	if l.pos < len(l.data) && l.data[l.pos] == '-' {
		l.pos++
	}
	if l.pos >= len(l.data) {
		return nil, ErrSyntax
	}
	if l.data[l.pos] == '0' {
		l.pos++
	} else if l.digits() == 0 {
		return nil, ErrSyntax
	}
	if l.pos < len(l.data) && l.data[l.pos] == '.' {
		l.pos++
		if l.digits() == 0 {
			return nil, ErrSyntax
		}
	}
	if l.pos < len(l.data) && (l.data[l.pos] == 'e' || l.data[l.pos] == 'E') {
		l.pos++
		if l.pos < len(l.data) && (l.data[l.pos] == '+' || l.data[l.pos] == '-') {
			l.pos++
		}
		if l.digits() == 0 {
			return nil, ErrSyntax
		}
	}
	return l.data[start:l.pos], nil
}

func (l *Lexer) digits() int {
	n := 0
	for l.pos < len(l.data) && l.data[l.pos] >= '0' && l.data[l.pos] <= '9' {
		l.pos++
		n++
	}
	return n
}

// count reads a value that should be a whole number from 0 to 2^53. Any
// other value is skipped and ok is false.
func (l *Lexer) Count() (n int64, ok bool, err error) {
	c, err := l.Peek()
	if err != nil {
		return 0, false, err
	}
	if c != '-' && (c < '0' || c > '9') {
		return 0, false, l.Skip()
	}
	b, err := l.Number()
	if err != nil {
		return 0, false, err
	}
	if len(b) > 16 {
		return 0, false, nil
	}
	for _, d := range b {
		if d < '0' || d > '9' {
			return 0, false, nil
		}
		n = n*10 + int64(d-'0')
	}
	return n, true, nil
}

// text reads a string value, or skips any other value and reports ok false.
func (l *Lexer) Text(limit int) (s []byte, cut, ok bool, err error) {
	c, err := l.Peek()
	if err != nil {
		return nil, false, false, err
	}
	if c != '"' {
		return nil, false, false, l.Skip()
	}
	s, cut, err = l.Str(limit)
	return s, cut, err == nil, err
}

// boolean reads true or false, or skips any other value and reports ok false.
func (l *Lexer) Boolean() (v, ok bool, err error) {
	c, err := l.Peek()
	if err != nil {
		return false, false, err
	}
	switch c {
	case 't':
		return true, true, l.Word("true")
	case 'f':
		return false, true, l.Word("false")
	}
	return false, false, l.Skip()
}
