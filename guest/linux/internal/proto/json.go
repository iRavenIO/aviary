package proto

import (
	"fmt"
	"slices"
	"strconv"
	"unicode/utf16"
	"unicode/utf8"
)

// MessageError is a refused message: not exactly a valid message of its
// channel and direction, or a field that breaks the schema or a limit.
type MessageError struct {
	Context string
	Detail  string
}

func (e *MessageError) Error() string {
	return "refused a vsock message (" + e.Context + "): " + e.Detail
}

func refuse(context, format string, args ...any) error {
	return &MessageError{Context: context, Detail: fmt.Sprintf(format, args...)}
}

// quoted is a short, escaped form of text that came from the peer, for an
// error message.
func quoted(text string) string {
	const limit = 64
	if utf8.RuneCountInString(text) <= limit {
		return strconv.Quote(text)
	}
	i, n := 0, 0
	for n < limit {
		_, size := utf8.DecodeRuneInString(text[i:])
		i += size
		n++
	}
	return strconv.Quote(text[:i]) + "..."
}

// valueKind is the kind of one JSON value as the guest protocol reads it.
type valueKind int

const (
	kindNull valueKind = iota
	kindBool
	kindInteger
	kindString
	kindArray
	kindObject
)

func (k valueKind) String() string {
	switch k {
	case kindNull:
		return "null"
	case kindBool:
		return "a boolean"
	case kindInteger:
		return "a number"
	case kindString:
		return "a string"
	case kindArray:
		return "a list"
	default:
		return "an object"
	}
}

// value is one JSON value. Numbers are whole numbers within MaxSafeInteger.
type value struct {
	kind valueKind
	b    bool
	n    int64
	s    string
	arr  []value
	obj  map[string]value
}

func stringValue(s string) value { return value{kind: kindString, s: s} }
func intValue(n int64) value     { return value{kind: kindInteger, n: n} }

func arrayValue(elements []value) value {
	if elements == nil {
		elements = []value{}
	}
	return value{kind: kindArray, arr: elements}
}

func objectValue(members map[string]value) value {
	if members == nil {
		members = map[string]value{}
	}
	return value{kind: kindObject, obj: members}
}

// parser is a strict JSON parser (RFC 8259) for one message.
//
// It refuses what the standard leaves to the reader, so the Swift and Go
// sides cannot read the same bytes differently: duplicate member names,
// invalid UTF-8, unpaired surrogate escapes, fractions and exponents,
// integers beyond 2^53 - 1, nesting beyond JSONDepth, more than JSONValues
// values, and anything after the value. It follows the Swift parser
// (WireJSONParser) step by step.
//
// One difference cannot change a result: Swift compares member names by
// Unicode canonical equivalence and Go by bytes. Two names that are
// equivalent but not equal count as a duplicate in Swift and as two names
// here. Every member name the protocol takes is ASCII with no other
// equivalent form, and environment names must be ASCII, so such a pair is
// refused on both sides, only for a different reason.
type parser struct {
	b       []byte
	context string
	i       int
	values  int
}

func parseMessage(b []byte, context string) (value, error) {
	p := &parser{b: b, context: context}
	v, err := p.parseValue(1)
	if err != nil {
		return value{}, err
	}
	p.skipWhitespace()
	if p.i != len(p.b) {
		return value{}, p.fail("data after the message")
	}
	return v, nil
}

func (p *parser) fail(detail string) error {
	return refuse(p.context, "%s at byte %d", detail, p.i)
}

func (p *parser) skipWhitespace() {
	for p.i < len(p.b) {
		switch p.b[p.i] {
		case ' ', '\t', '\n', '\r':
			p.i++
		default:
			return
		}
	}
}

func (p *parser) parseValue(depth int) (value, error) {
	p.skipWhitespace()
	p.values++
	if p.values > JSONValues {
		return value{}, p.fail("too many values")
	}
	if p.i >= len(p.b) {
		return value{}, p.fail("the message ends early")
	}
	switch c := p.b[p.i]; {
	case c == '{':
		return p.parseObject(depth)
	case c == '[':
		return p.parseArray(depth)
	case c == '"':
		s, err := p.parseString()
		return stringValue(s), err
	case c == 't':
		return value{kind: kindBool, b: true}, p.parseLiteral("true")
	case c == 'f':
		return value{kind: kindBool}, p.parseLiteral("false")
	case c == 'n':
		return value{kind: kindNull}, p.parseLiteral("null")
	case c == '-' || ('0' <= c && c <= '9'):
		n, err := p.parseInteger()
		return intValue(n), err
	default:
		return value{}, p.fail("unexpected character")
	}
}

func (p *parser) parseLiteral(word string) error {
	if len(p.b)-p.i < len(word) || string(p.b[p.i:p.i+len(word)]) != word {
		return p.fail("unexpected character")
	}
	p.i += len(word)
	return nil
}

func (p *parser) parseObject(depth int) (value, error) {
	if depth > JSONDepth {
		return value{}, p.fail("nesting too deep")
	}
	p.i++
	members := map[string]value{}
	p.skipWhitespace()
	if p.i < len(p.b) && p.b[p.i] == '}' {
		p.i++
		return objectValue(members), nil
	}
	for {
		p.skipWhitespace()
		if p.i >= len(p.b) || p.b[p.i] != '"' {
			return value{}, p.fail("expected a member name")
		}
		name, err := p.parseString()
		if err != nil {
			return value{}, err
		}
		p.skipWhitespace()
		if p.i >= len(p.b) || p.b[p.i] != ':' {
			return value{}, p.fail(`expected ":"`)
		}
		p.i++
		v, err := p.parseValue(depth + 1)
		if err != nil {
			return value{}, err
		}
		if _, dup := members[name]; dup {
			return value{}, p.fail("duplicate member " + quoted(name))
		}
		members[name] = v
		p.skipWhitespace()
		if p.i >= len(p.b) {
			return value{}, p.fail("the message ends early")
		}
		if p.b[p.i] == ',' {
			p.i++
			continue
		}
		if p.b[p.i] != '}' {
			return value{}, p.fail(`expected "," or "}"`)
		}
		p.i++
		return objectValue(members), nil
	}
}

func (p *parser) parseArray(depth int) (value, error) {
	if depth > JSONDepth {
		return value{}, p.fail("nesting too deep")
	}
	p.i++
	elements := []value{}
	p.skipWhitespace()
	if p.i < len(p.b) && p.b[p.i] == ']' {
		p.i++
		return arrayValue(elements), nil
	}
	for {
		v, err := p.parseValue(depth + 1)
		if err != nil {
			return value{}, err
		}
		elements = append(elements, v)
		p.skipWhitespace()
		if p.i >= len(p.b) {
			return value{}, p.fail("the message ends early")
		}
		if p.b[p.i] == ',' {
			p.i++
			continue
		}
		if p.b[p.i] != ']' {
			return value{}, p.fail(`expected "," or "]"`)
		}
		p.i++
		return arrayValue(elements), nil
	}
}

// parseInteger reads a whole number: an optional minus, then 0 or a digit
// sequence without a leading zero. "-0" is 0.
func (p *parser) parseInteger() (int64, error) {
	start := p.i
	negative := false
	if p.b[p.i] == '-' {
		negative = true
		p.i++
	}
	digitsStart := p.i
	for p.i < len(p.b) && '0' <= p.b[p.i] && p.b[p.i] <= '9' {
		p.i++
	}
	digits := p.i - digitsStart
	if digits == 0 {
		return 0, p.fail("a number without digits")
	}
	if digits > 1 && p.b[digitsStart] == '0' {
		return 0, p.fail("a number with a leading zero")
	}
	if p.i < len(p.b) && (p.b[p.i] == '.' || p.b[p.i] == 'e' || p.b[p.i] == 'E') {
		return 0, p.fail("only whole numbers without an exponent are accepted")
	}
	// 2^53 - 1 has 16 digits; more cannot be in range and could overflow.
	if digits > 16 {
		return 0, refuse(p.context, "a number beyond 2^53 - 1 at byte %d", start)
	}
	var magnitude int64
	for _, c := range p.b[digitsStart:p.i] {
		magnitude = magnitude*10 + int64(c-'0')
	}
	if magnitude > MaxSafeInteger {
		return 0, refuse(p.context, "a number beyond 2^53 - 1 at byte %d", start)
	}
	if negative {
		return -magnitude, nil
	}
	return magnitude, nil
}

func (p *parser) parseString() (string, error) {
	p.i++
	var out []byte
	for {
		if p.i >= len(p.b) {
			return "", p.fail("a string without its closing quote")
		}
		c := p.b[p.i]
		switch {
		case c == '"':
			p.i++
			if !utf8.Valid(out) {
				return "", p.fail("a string that is not valid UTF-8")
			}
			return string(out), nil
		case c == '\\':
			p.i++
			var err error
			if out, err = p.parseEscape(out); err != nil {
				return "", err
			}
		case c < 0x20:
			return "", p.fail("a control character inside a string")
		default:
			out = append(out, c)
			p.i++
		}
	}
}

func (p *parser) parseEscape(out []byte) ([]byte, error) {
	if p.i >= len(p.b) {
		return nil, p.fail("a string without its closing quote")
	}
	c := p.b[p.i]
	p.i++
	switch c {
	case '"':
		return append(out, '"'), nil
	case '\\':
		return append(out, '\\'), nil
	case '/':
		return append(out, '/'), nil
	case 'b':
		return append(out, 0x08), nil
	case 'f':
		return append(out, 0x0C), nil
	case 'n':
		return append(out, 0x0A), nil
	case 'r':
		return append(out, 0x0D), nil
	case 't':
		return append(out, 0x09), nil
	case 'u':
		high, err := p.parseHex4()
		if err != nil {
			return nil, err
		}
		r := rune(high)
		switch {
		case 0xD800 <= r && r <= 0xDBFF:
			if len(p.b)-p.i < 2 || p.b[p.i] != '\\' || p.b[p.i+1] != 'u' {
				return nil, p.fail("an unpaired surrogate escape")
			}
			p.i += 2
			low, err := p.parseHex4()
			if err != nil {
				return nil, err
			}
			if low < 0xDC00 || low > 0xDFFF {
				return nil, p.fail("an unpaired surrogate escape")
			}
			r = 0x10000 + (r-0xD800)<<10 + (rune(low) - 0xDC00)
		case 0xDC00 <= r && r <= 0xDFFF:
			return nil, p.fail("an unpaired surrogate escape")
		}
		return utf8.AppendRune(out, r), nil
	default:
		return nil, p.fail("an invalid escape")
	}
}

func (p *parser) parseHex4() (uint16, error) {
	if len(p.b)-p.i < 4 {
		return 0, p.fail("an invalid escape")
	}
	var v uint16
	for range 4 {
		c := p.b[p.i]
		var d byte
		switch {
		case '0' <= c && c <= '9':
			d = c - '0'
		case 'a' <= c && c <= 'f':
			d = c - 'a' + 10
		case 'A' <= c && c <= 'F':
			d = c - 'A' + 10
		default:
			return 0, p.fail("an invalid escape")
		}
		v = v<<4 | uint16(d)
		p.i++
	}
	return v, nil
}

// Canonical JSON (RFC 8785), as the Swift side writes it: object members
// sorted by the UTF-16 code units of their names, no whitespace, UTF-8,
// strings escaped as ECMAScript JSON.stringify does, and numbers written as
// ECMAScript does. Every number here is a whole number within
// MaxSafeInteger, which ECMAScript writes as plain decimal digits.

func encodeCanonical(v value) ([]byte, error) {
	return appendCanonical(nil, v)
}

func appendCanonical(out []byte, v value) ([]byte, error) {
	var err error
	switch v.kind {
	case kindNull:
		out = append(out, "null"...)
	case kindBool:
		out = strconv.AppendBool(out, v.b)
	case kindInteger:
		if v.n > MaxSafeInteger || v.n < -MaxSafeInteger {
			return nil, fmt.Errorf("proto: the integer %d has no exact JSON number", v.n)
		}
		out = strconv.AppendInt(out, v.n, 10)
	case kindString:
		if out, err = appendString(out, v.s); err != nil {
			return nil, err
		}
	case kindArray:
		out = append(out, '[')
		for i, e := range v.arr {
			if i > 0 {
				out = append(out, ',')
			}
			if out, err = appendCanonical(out, e); err != nil {
				return nil, err
			}
		}
		out = append(out, ']')
	case kindObject:
		names := make([]string, 0, len(v.obj))
		for name := range v.obj {
			names = append(names, name)
		}
		slices.SortFunc(names, compareUTF16)
		out = append(out, '{')
		for i, name := range names {
			if i > 0 {
				out = append(out, ',')
			}
			if out, err = appendString(out, name); err != nil {
				return nil, err
			}
			out = append(out, ':')
			if out, err = appendCanonical(out, v.obj[name]); err != nil {
				return nil, err
			}
		}
		out = append(out, '}')
	}
	return out, nil
}

// compareUTF16 orders two strings by their UTF-16 code units (RFC 8785
// section 3.2.3).
func compareUTF16(a, b string) int {
	return slices.Compare(utf16.Encode([]rune(a)), utf16.Encode([]rune(b)))
}

const hexDigits = "0123456789abcdef"

// appendString writes a string with the escapes of RFC 8785 section
// 3.2.2.2: only '"', '\' and the controls below U+0020 are escaped;
// everything else is written as UTF-8. A string that is not valid UTF-8
// cannot be written.
func appendString(out []byte, s string) ([]byte, error) {
	if !utf8.ValidString(s) {
		return nil, fmt.Errorf("proto: a string that is not valid UTF-8")
	}
	out = append(out, '"')
	for _, r := range s {
		switch r {
		case '"':
			out = append(out, '\\', '"')
		case '\\':
			out = append(out, '\\', '\\')
		case 0x08:
			out = append(out, '\\', 'b')
		case 0x09:
			out = append(out, '\\', 't')
		case 0x0A:
			out = append(out, '\\', 'n')
		case 0x0C:
			out = append(out, '\\', 'f')
		case 0x0D:
			out = append(out, '\\', 'r')
		default:
			if r < 0x20 {
				out = append(out, '\\', 'u', '0', '0', hexDigits[r>>4], hexDigits[r&0x0F])
			} else {
				out = utf8.AppendRune(out, r)
			}
		}
	}
	return append(out, '"'), nil
}
