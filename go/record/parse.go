package record

import (
	"fmt"
	"math"
	"strconv"
	"unicode/utf8"
)

const (
	// MaxRecord is the most bytes of an event record.
	MaxRecord = 32 * 1024
	// MaxLine is the most bytes of a line of an export file that is not a record.
	MaxLine = 16 * 1024 * 1024
	// MaxDepth is how deep arrays and objects may be nested. The outer one is level 1.
	MaxDepth = 64
)

// ParseError says where a text breaks the rules, and which one.
type ParseError struct {
	Offset int
	Reason string
}

func (e *ParseError) Error() string {
	return fmt.Sprintf("not a JSON value of a log: %s at byte %d", e.Reason, e.Offset)
}

// Parse reads one JSON value under the reading rules of the contract (section 2) and refuses every
// other text. A text of more than limit bytes is refused before it is read. The tree takes up to
// about 100 times the bytes of a hostile text, so give the smallest limit that fits: MaxRecord for
// a record, at most MaxLine for anything else.
func Parse(data []byte, limit int) (Value, error) { return parse(data, limit, false) }

// ParsePlain reads any JSON text of RFC 8259, with the same limits of size and depth. It also takes
// what the strict rules refuse and a program may still send: null, a number that is too large, a
// name that is not ASCII and a name written twice. It refuses text that is not UTF-8 and a lone
// surrogate, which no log can hold. Nothing that is judged as evidence is read with it.
func ParsePlain(data []byte, limit int) (Value, error) { return parse(data, limit, true) }

func parse(data []byte, limit int, plain bool) (Value, error) {
	if len(data) > limit {
		return Value{}, &ParseError{Offset: max(limit, 0), Reason: "the text is too long"}
	}
	r := reader{data: data, plain: plain}
	v, err := r.value(0)
	if err != nil {
		return Value{}, err
	}
	r.space()
	if r.at < len(data) {
		return Value{}, r.fail("text after the value")
	}
	return v, nil
}

type reader struct {
	data  []byte
	at    int
	plain bool
}

func (r *reader) fail(reason string) error { return &ParseError{Offset: r.at, Reason: reason} }

// peek gives the next byte, or 0 at the end. A 0 is no token of JSON, so the two need no telling
// apart.
func (r *reader) peek() byte {
	if r.at < len(r.data) {
		return r.data[r.at]
	}
	return 0
}

func (r *reader) space() {
	for r.at < len(r.data) {
		switch r.data[r.at] {
		case ' ', '\t', '\n', '\r':
			r.at++
		default:
			return
		}
	}
}

func (r *reader) value(depth int) (Value, error) {
	r.space()
	switch c := r.peek(); {
	case c == '{' || c == '[':
		if depth >= MaxDepth {
			return Value{}, r.fail("too many levels")
		}
		r.at++
		if c == '{' {
			return r.object(depth + 1)
		}
		return r.array(depth + 1)
	case c == '"':
		text, err := r.text()
		return Value{kind: Text, text: text}, err
	case c == '-' || digit(c):
		return r.number()
	case r.word("true"):
		return BoolValue(true), nil
	case r.word("false"):
		return BoolValue(false), nil
	case r.plain && r.word("null"):
		return NullValue(), nil
	}
	return Value{}, r.fail("no value")
}

func (r *reader) word(word string) bool {
	if len(r.data)-r.at < len(word) || string(r.data[r.at:r.at+len(word)]) != word {
		return false
	}
	r.at += len(word)
	return true
}

func (r *reader) array(depth int) (Value, error) {
	var items []Value
	r.space()
	if r.peek() == ']' {
		r.at++
		return Value{kind: Array, inner: &inner{}}, nil
	}
	for {
		item, err := r.value(depth)
		if err != nil {
			return Value{}, err
		}
		items = append(items, item)
		r.space()
		switch r.peek() {
		case ',':
			r.at++
		case ']':
			r.at++
			return Value{kind: Array, inner: &inner{items: items}}, nil
		default:
			return Value{}, r.fail("no end of an array")
		}
	}
}

func (r *reader) object(depth int) (Value, error) {
	var members []Member
	start := r.at
	r.space()
	if r.peek() == '}' {
		r.at++
		return Value{kind: Object, inner: &inner{}}, nil
	}
	for {
		r.space()
		if r.peek() != '"' {
			return Value{}, r.fail("no name")
		}
		from := r.at
		name, err := r.text()
		if err != nil {
			return Value{}, err
		}
		if !r.plain && !ascii(name) {
			return Value{}, &ParseError{Offset: from, Reason: "a name that is not ASCII"}
		}
		r.space()
		if r.peek() != ':' {
			return Value{}, r.fail("no colon after a name")
		}
		r.at++
		value, err := r.value(depth)
		if err != nil {
			return Value{}, err
		}
		members = append(members, Member{Name: name, Value: value})
		r.space()
		switch r.peek() {
		case ',':
			r.at++
			continue
		case '}':
			r.at++
		default:
			return Value{}, r.fail("no end of an object")
		}
		made := objectOf(members)
		if !r.plain && nameTwice(members) {
			return Value{}, &ParseError{Offset: start, Reason: "a name twice in one object"}
		}
		return made, nil
	}
}

// nameTwice looks at members in canonical order, where equal names stand beside each other.
func nameTwice(members []Member) bool {
	for i := 1; i < len(members); i++ {
		if members[i].Name == members[i-1].Name {
			return true
		}
	}
	return false
}

func ascii(text string) bool {
	for i := range len(text) {
		if text[i] >= utf8.RuneSelf {
			return false
		}
	}
	return true
}

func digit(c byte) bool { return c >= '0' && c <= '9' }

// text reads a string; the next byte is its opening quote.
func (r *reader) text() (string, error) {
	r.at++
	from := r.at
	var out []byte // set at the first escape; until then the string is a part of the data
	for r.at < len(r.data) {
		c := r.data[r.at]
		switch {
		case c == '"':
			text := r.data[from:r.at]
			r.at++
			return string(append(out, text...)), nil
		case c < 0x20:
			return "", r.fail("a control character in a string")
		case c == '\\':
			out = append(out, r.data[from:r.at]...)
			char, err := r.escape()
			if err != nil {
				return "", err
			}
			out = utf8.AppendRune(out, char)
			from = r.at
		case c < utf8.RuneSelf:
			r.at++
		default:
			char, size := utf8.DecodeRune(r.data[r.at:])
			if char == utf8.RuneError && size <= 1 {
				return "", r.fail("a string that is not UTF-8")
			}
			r.at += size
		}
	}
	return "", r.fail("no end of a string")
}

func (r *reader) escape() (rune, error) {
	r.at++
	c := r.peek()
	r.at++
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
	default:
		r.at -= 2
		return 0, r.fail("an unknown escape")
	}
	unit, ok := r.hex4()
	if !ok {
		return 0, r.fail("an escape without four hex digits")
	}
	switch {
	case unit < 0xD800 || unit > 0xDFFF:
		return unit, nil
	case unit < 0xDC00 && r.word(`\u`):
		if low, ok := r.hex4(); ok && low >= 0xDC00 && low <= 0xDFFF {
			return 0x10000 + (unit-0xD800)<<10 + (low - 0xDC00), nil
		}
	}
	return 0, r.fail("a lone surrogate")
}

func (r *reader) hex4() (rune, bool) {
	if len(r.data)-r.at < 4 {
		return 0, false
	}
	var unit rune
	for _, c := range r.data[r.at : r.at+4] {
		switch {
		case digit(c):
			unit = unit<<4 + rune(c-'0')
		case c >= 'a' && c <= 'f':
			unit = unit<<4 + rune(c-'a') + 10
		case c >= 'A' && c <= 'F':
			unit = unit<<4 + rune(c-'A') + 10
		default:
			return 0, false
		}
	}
	r.at += 4
	return unit, true
}

// digits passes over digits and says whether there was one.
func (r *reader) digits() bool {
	from := r.at
	for digit(r.peek()) {
		r.at++
	}
	return r.at > from
}

func (r *reader) number() (Value, error) {
	from := r.at
	if r.peek() == '-' {
		r.at++
	}
	first := r.at
	if !r.digits() {
		return Value{}, r.fail("a number without digits")
	}
	if r.data[first] == '0' && r.at-first > 1 {
		return Value{}, &ParseError{Offset: first, Reason: "a number with a zero in front"}
	}
	whole := true
	if r.peek() == '.' {
		whole = false
		r.at++
		if !r.digits() {
			return Value{}, r.fail("a number that ends with its point")
		}
	}
	if c := r.peek(); c == 'e' || c == 'E' {
		whole = false
		r.at++
		if c := r.peek(); c == '+' || c == '-' {
			r.at++
		}
		if !r.digits() {
			return Value{}, r.fail("an exponent without digits")
		}
	}
	text := string(r.data[from:r.at])
	// Digits alone are judged as they stand, every other form after rounding to a 64-bit float.
	if whole {
		if number, err := strconv.ParseInt(text, 10, 64); err == nil &&
			number >= -maxWhole && number <= maxWhole {
			return Value{kind: Number, num: float64(number)}, nil
		}
	} else if number, err := strconv.ParseFloat(text, 64); err == nil &&
		(number != math.Trunc(number) || math.Abs(number) <= maxWhole) {
		return Value{kind: Number, num: number}, nil
	}
	if !r.plain {
		return Value{}, &ParseError{Offset: from, Reason: "a number above 2^53"}
	}
	return Value{kind: Number, beyond: true, text: text}, nil
}
