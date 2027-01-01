package policy

import (
	"encoding/binary"
	"math"
	"slices"
	"strconv"
	"strings"
)

// Kind says what a Value is.
type Kind uint8

// The kinds of a Value. Absent is the zero Value: there is no value.
const (
	Absent Kind = iota
	Null
	Bool
	Number
	Text
	List
	Map
)

// maxNumber is 2^53, the largest size of a number (contract, section 2).
const maxNumber = 1 << 53

// Value is one value of a policy or of a settings file. It does not change after it was made.
type Value struct {
	kind  Kind
	flag  bool
	line  int32
	num   float64
	text  string
	inner *inner
}

// inner holds the parts of a list or a map. It is apart so that a plain value stays small: a hostile
// file can hold one value in every two bytes.
type inner struct {
	items   []Value
	members []Member
}

// Member is one name of a map with its value.
type Member struct {
	Name  string
	Value Value
}

func boolOf(flag bool) Value { return Value{kind: Bool, flag: flag} }

// BoolValue makes a value, for the rows of a [Table].
func BoolValue(flag bool) Value { return Value{kind: Bool, flag: flag} }

// NumberValue makes a value of a finite number.
func NumberValue(number float64) Value { return numberOf(number) }

// TextValue makes a value.
func TextValue(text string) Value { return textOf(text) }

// TextsValue makes a list.
func TextsValue(texts ...string) Value {
	items := make([]Value, len(texts))
	for i, text := range texts {
		items[i] = textOf(text)
	}
	return listOf(items)
}

func numberOf(number float64) Value         { return Value{kind: Number, num: number + 0} }
func textOf(text string) Value              { return Value{kind: Text, text: text} }
func listOf(items []Value) Value            { return Value{kind: List, inner: &inner{items: items}} }
func mapOf(members ...Member) Value         { return Value{kind: Map, inner: &inner{members: members}} }
func (v Value) at(line int) Value           { v.line = int32(min(line, math.MaxInt32)); return v }
func (v Value) isText(text string) bool     { return v.kind == Text && v.text == text }
func (v Value) isBool(flag bool) bool       { return v.kind == Bool && v.flag == flag }
func (v Value) whole() bool                 { return v.kind == Number && v.num == math.Trunc(v.num) }
func (v Value) more(than float64) bool      { return v.kind == Number && v.num > than }
func (v Value) empty() bool                 { return len(v.items()) == 0 && len(v.members()) == 0 }
func within(name string, value Value) Value { return mapOf(Member{Name: name, Value: value}) }

// Kind of the value.
func (v Value) Kind() Kind { return v.kind }

// Line of the file where the value starts, from 1, or 0 for a value from no file.
func (v Value) Line() int { return int(v.line) }

// Bool gives a true or false.
func (v Value) Bool() (flag, ok bool) { return v.flag, v.kind == Bool }

// Text gives a text.
func (v Value) Text() (string, bool) { return v.text, v.kind == Text }

// Number gives a number, a 64-bit float of at most 2^53 in size.
func (v Value) Number() (float64, bool) { return v.num, v.kind == Number }

// Items gives a copy of the entries of a list, and nothing for another kind.
func (v Value) Items() []Value { return slices.Clone(v.items()) }

// Members gives a copy of the members of a map in the order of the file, and nothing for another
// kind.
func (v Value) Members() []Member { return slices.Clone(v.members()) }

func (v Value) items() []Value {
	if v.kind != List {
		return nil
	}
	return v.inner.items
}

func (v Value) members() []Member {
	if v.kind != Map {
		return nil
	}
	return v.inner.members
}

// Get gives the member of that name, or an Absent value.
func (v Value) Get(name string) Value {
	name = normal(name)
	for _, m := range v.members() {
		if m.Name == name || normal(m.Name) == name {
			return m.Value
		}
	}
	return Value{}
}

// under gives the value at a path of names, or an Absent value.
func (v Value) under(names ...string) Value {
	for _, name := range names {
		v = v.Get(name)
	}
	return v
}

// Equal says whether two values are the same: texts under canonical equivalence of Unicode, numbers
// as 64-bit floats, lists in order, maps in any order.
func (v Value) Equal(w Value) bool {
	switch {
	case v.kind != w.kind:
		return false
	case v.kind == List || v.kind == Map:
		return v.identity() == w.identity()
	case v.kind == Text:
		return sameText(v.text, w.text)
	}
	return v.flag == w.flag && v.num == w.num
}

// identity is a text that two values share exactly when they are equal.
func (v Value) identity() string { return string(v.appendIdentity(nil)) }

func (v Value) appendIdentity(out []byte) []byte {
	appendText := func(text string) {
		text = normal(text)
		out = binary.AppendUvarint(out, uint64(len(text)))
		out = append(out, text...)
	}
	out = append(out, byte(v.kind))
	switch v.kind {
	case Bool:
		return strconv.AppendBool(out, v.flag)
	case Number:
		return binary.BigEndian.AppendUint64(out, math.Float64bits(v.num))
	case Text:
		appendText(v.text)
	case List:
		out = binary.AppendUvarint(out, uint64(len(v.inner.items)))
		for _, item := range v.inner.items {
			out = item.appendIdentity(out)
		}
	case Map:
		members := slices.Clone(v.inner.members)
		slices.SortFunc(members, func(a, b Member) int { return strings.Compare(normal(a.Name), normal(b.Name)) })
		out = binary.AppendUvarint(out, uint64(len(members)))
		for _, m := range members {
			appendText(m.Name)
			out = m.Value.appendIdentity(out)
		}
	}
	return out
}

// MarshalJSON writes the value as JSON, the members in their order.
func (v Value) MarshalJSON() ([]byte, error) { return v.appendJSON(nil), nil }

func (v Value) appendJSON(out []byte) []byte {
	switch v.kind {
	case Bool:
		return strconv.AppendBool(out, v.flag)
	case Number:
		return strconv.AppendFloat(out, v.num, 'f', -1, 64)
	case Text:
		return appendJSONText(out, v.text)
	case List:
		out = append(out, '[')
		for i, item := range v.inner.items {
			if i > 0 {
				out = append(out, ',')
			}
			out = item.appendJSON(out)
		}
		return append(out, ']')
	case Map:
		out = append(out, '{')
		for i, m := range v.inner.members {
			if i > 0 {
				out = append(out, ',')
			}
			out = append(appendJSONText(out, m.Name), ':')
			out = m.Value.appendJSON(out)
		}
		return append(out, '}')
	}
	return append(out, "null"...)
}

func appendJSONText(out []byte, text string) []byte {
	const hex = "0123456789abcdef"
	out = append(out, '"')
	for i := range len(text) {
		switch c := text[i]; {
		case c == '"' || c == '\\':
			out = append(out, '\\', c)
		case c < 0x20:
			out = append(out, '\\', 'u', '0', '0', hex[c>>4], hex[c&15])
		default:
			out = append(out, c)
		}
	}
	return append(out, '"')
}

// plain is a value as a person reads it: a text itself, a number in decimal digits.
func (v Value) plain() string {
	switch v.kind {
	case Text:
		return v.text
	case List:
		return "a list"
	case Map:
		return "a map"
	}
	return string(v.appendJSON(nil))
}

// shown is a value in a message: a text in quotes, cut when it is long.
func (v Value) shown() string {
	if v.kind == Text {
		return quoted(v.text)
	}
	return v.plain()
}

// quoted puts a text of a file in quotes, with escapes for everything but plain characters.
func quoted(text string) string {
	const most = 80
	if len(text) > most {
		return strconv.QuoteToASCII(strings.ToValidUTF8(text[:most], "")) + " and more"
	}
	return strconv.QuoteToASCII(text)
}
