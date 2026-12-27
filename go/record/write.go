package record

import (
	"errors"
	"math"
	"strconv"
	"strings"
	"unicode/utf8"
)

// ErrRules is the error for a value that the strict rules of the contract refuse.
var ErrRules = errors.New("the value breaks the rules of canonical JSON")

// errNoJSON is the error for a value that no JSON text can hold.
var errNoJSON = errors.New("the value has no JSON text")

// Canonical gives the canonical bytes: the only form in which a record, a seal or an installation
// body is written. It refuses, with ErrRules, everything that Parse would refuse.
func (v Value) Canonical() ([]byte, error) { return writer{names: asciiNames}.write(v, 0) }

// Plain gives ordinary JSON text of a value that Canonical may refuse, with every digit, every null
// and every name. It is the content of a blob whose record has attrs_form "raw".
func (v Value) Plain() ([]byte, error) { return writer{names: anyNames, plain: true}.write(v, 0) }

type nameRule bool

const (
	asciiNames nameRule = false
	anyNames   nameRule = true
)

type writer struct {
	names nameRule
	// plain writes what the strict rules refuse.
	plain bool
	// leaveOutNull drops a member that is null; an absent value has no member.
	leaveOutNull bool
}

// write gives the text of v, which stands below depth levels of a larger value.
func (w writer) write(v Value, depth int) ([]byte, error) { return w.append(nil, v, depth) }

func (w writer) append(out []byte, v Value, depth int) ([]byte, error) {
	switch v.kind {
	case Bool:
		return strconv.AppendBool(out, v.flag), nil
	case Text:
		return appendText(out, v.text)
	case written:
		return append(out, v.text...), nil
	case Number:
		switch {
		case !v.beyond:
			return appendNumber(out, v.num), nil
		case !w.plain:
			return nil, ErrRules
		case v.text != "":
			return append(out, v.text...), nil
		}
		return nil, errNoJSON
	case Null:
		if !w.plain {
			return nil, ErrRules
		}
		return append(out, "null"...), nil
	case Array, Object:
		if depth >= MaxDepth {
			return nil, ErrRules
		}
		if v.kind == Array {
			return w.array(out, v.inner.items, depth+1)
		}
		return w.object(out, v.inner.members, depth+1)
	}
	return nil, errNoJSON
}

func (w writer) array(out []byte, items []Value, depth int) ([]byte, error) {
	out = append(out, '[')
	for i, item := range items {
		if i > 0 {
			out = append(out, ',')
		}
		var err error
		if out, err = w.append(out, item, depth); err != nil {
			return nil, err
		}
	}
	return append(out, ']'), nil
}

func (w writer) object(out []byte, members []Member, depth int) ([]byte, error) {
	if !w.plain && nameTwice(members) {
		return nil, ErrRules
	}
	out = append(out, '{')
	empty := true
	for _, member := range members {
		if w.leaveOutNull && member.Value.kind == Null {
			continue
		}
		if w.names == asciiNames && !ascii(member.Name) {
			return nil, ErrRules
		}
		if !empty {
			out = append(out, ',')
		}
		empty = false
		var err error
		if out, err = appendText(out, member.Name); err != nil {
			return nil, err
		}
		if out, err = w.append(append(out, ':'), member.Value, depth); err != nil {
			return nil, err
		}
	}
	return append(out, '}'), nil
}

func appendText(out []byte, text string) ([]byte, error) {
	if !utf8.ValidString(text) {
		return nil, errNoJSON
	}
	const hex = "0123456789abcdef"
	out = append(out, '"')
	from := 0
	for i := range len(text) {
		c := text[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			continue
		}
		out = append(out, text[from:i]...)
		from = i + 1
		switch c {
		case '"', '\\':
			out = append(out, '\\', c)
		case '\b':
			out = append(out, '\\', 'b')
		case '\t':
			out = append(out, '\\', 't')
		case '\n':
			out = append(out, '\\', 'n')
		case '\f':
			out = append(out, '\\', 'f')
		case '\r':
			out = append(out, '\\', 'r')
		default:
			out = append(out, '\\', 'u', '0', '0', hex[c>>4], hex[c&0xF])
		}
	}
	return append(append(out, text[from:]...), '"'), nil
}

// appendNumber writes the shortest digits that give the same float, laid out as ECMAScript does.
// A whole number above 2^53 does not come here, so the exponents of large numbers never arise.
func appendNumber(out []byte, number float64) []byte {
	if number == 0 {
		return append(out, '0') // -0 too
	}
	if number == math.Trunc(number) {
		return strconv.AppendInt(out, int64(number), 10)
	}
	if number < 0 {
		out = append(out, '-')
		number = -number
	}
	// The form of strconv is d.ddde-dd. ECMAScript writes a point when the first digit stands at
	// most six places after it (0.000001), and an exponent without a zero in front below that.
	if number >= 1e-6 {
		return strconv.AppendFloat(out, number, 'f', -1, 64)
	}
	mantissa, exponent, _ := strings.Cut(strconv.FormatFloat(number, 'e', -1, 64), "e-")
	out = append(append(out, mantissa...), "e-"...)
	return append(out, strings.TrimLeft(exponent, "0")...)
}
