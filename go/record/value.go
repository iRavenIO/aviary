package record

import (
	"math"
	"slices"
	"strconv"
)

// Kind says what a Value is.
type Kind uint8

// The kinds of a Value. Absent is the zero Value: there is no value, and no JSON text for it.
const (
	Absent Kind = iota
	Null
	Bool
	Number
	Text
	Array
	Object
	// written is canonical text that this package made already, on its way into a record.
	written
)

// maxWhole is 2^53, the largest whole number a log holds.
const maxWhole = 1 << 53

// Value is one JSON value. It does not change after it was made. A Value can hold things the strict
// rules refuse, because attributes come from programs that do not know the rules; the writer then
// says so.
type Value struct {
	kind Kind
	flag bool
	// beyond: a number the strict rules refuse. text then has its digits, when it has any.
	beyond bool
	num    float64
	text   string
	inner  *inner
}

// inner holds the parts of an array or an object. It is apart so that a plain value stays small:
// a hostile text can hold one value in every two bytes.
type inner struct {
	items   []Value
	members []Member
}

// Member is one name of an object with its value.
type Member struct {
	Name  string
	Value Value
}

// Field makes a member.
func Field(name string, value Value) Member { return Member{Name: name, Value: value} }

// NullValue is the JSON null, which no log holds. The writer leaves out a member of the attributes
// that is null.
func NullValue() Value { return Value{kind: Null} }

// BoolValue is true or false.
func BoolValue(flag bool) Value { return Value{kind: Bool, flag: flag} }

// TextValue is a string. The writer refuses one that is not UTF-8.
func TextValue(text string) Value { return Value{kind: Text, text: text} }

// WholeValue is a whole number. It keeps every digit, also above 2^53.
func WholeValue(number int64) Value {
	v := Value{kind: Number, num: float64(number)}
	if number > maxWhole || number < -maxWhole {
		v.beyond, v.text = true, strconv.FormatInt(number, 10)
	}
	return v
}

// NumberValue is a 64-bit float.
func NumberValue(number float64) Value {
	v := Value{kind: Number, num: number}
	switch {
	case math.IsNaN(number) || math.IsInf(number, 0):
		v.beyond = true
	case number == math.Trunc(number) && math.Abs(number) > maxWhole:
		v.beyond, v.text = true, strconv.FormatFloat(number, 'g', -1, 64)
	}
	return v
}

// ArrayValue is an array of the items.
func ArrayValue(items ...Value) Value {
	return Value{kind: Array, inner: &inner{items: slices.Clone(items)}}
}

// ObjectValue is an object of the members, in any order. A member whose value is Absent is left out.
func ObjectValue(members ...Member) Value {
	kept := make([]Member, 0, len(members))
	for _, member := range members {
		if member.Value.kind != Absent {
			kept = append(kept, member)
		}
	}
	return objectOf(kept)
}

// objectOf takes the slice over and puts the members in canonical order. Two of one name stay
// beside each other, where the reader and the writer find them.
func objectOf(members []Member) Value {
	slices.SortStableFunc(members, func(a, b Member) int { return compareUTF16(a.Name, b.Name) })
	return Value{kind: Object, inner: &inner{members: members}}
}

// Kind of the value.
func (v Value) Kind() Kind { return v.kind }

// Bool gives a true or false.
func (v Value) Bool() (flag, ok bool) { return v.flag, v.kind == Bool }

// Text gives a string.
func (v Value) Text() (string, bool) {
	if v.kind != Text {
		return "", false
	}
	return v.text, true
}

// Number gives a number, as the 64-bit float that a log holds.
func (v Value) Number() (float64, bool) {
	if v.kind != Number || v.beyond {
		return 0, false
	}
	return v.num, true
}

// Whole gives a whole number of at most 2^53 in size. 3.0 is 3; 3.5 is no whole number.
func (v Value) Whole() (int64, bool) {
	if v.kind != Number || v.beyond || v.num != math.Trunc(v.num) {
		return 0, false
	}
	return int64(v.num), true
}

// Items gives a copy of the items of an array, and nothing for another kind.
func (v Value) Items() []Value {
	if v.kind != Array {
		return nil
	}
	return slices.Clone(v.inner.items)
}

// Members gives a copy of the members of an object in canonical order, and nothing for another kind.
func (v Value) Members() []Member {
	if v.kind != Object {
		return nil
	}
	return slices.Clone(v.inner.members)
}

// Get gives the member of that name, or an Absent value. Names are equal when their bytes are.
func (v Value) Get(name string) Value {
	if v.kind != Object {
		return Value{}
	}
	at, found := slices.BinarySearchFunc(v.inner.members, name,
		func(m Member, name string) int { return compareUTF16(m.Name, name) })
	if !found {
		return Value{}
	}
	return v.inner.members[at].Value
}

// compareUTF16 orders two UTF-8 texts by their UTF-16 code units. That is the order of the bytes,
// except that the characters above U+FFFF (first byte F0 and up) come before U+E000 to U+FFFF
// (first byte EE and EF), because UTF-16 writes them with units from D800 on.
func compareUTF16(a, b string) int {
	for i := range min(len(a), len(b)) {
		if a[i] != b[i] {
			return int(utf16Rank(a[i])) - int(utf16Rank(b[i]))
		}
	}
	return len(a) - len(b)
}

func utf16Rank(b byte) byte {
	switch {
	case b >= 0xF0:
		return b - 2
	case b >= 0xEE:
		return b + 0x10
	}
	return b
}
