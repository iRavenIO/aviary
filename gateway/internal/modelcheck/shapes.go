package modelcheck

// Bounded shapes for the top-level fields Codex sends in ChatGPT mode beside
// the Responses API fields (review of C88, S3). Their meaning is not known,
// so each is held to a small shape that can carry no tool, file or nested
// setting: a short country code, a short list of short names, or a small
// object of scalars or of strings. Null passes where the field's types allow
// it.
//
// Spec is silent: on these fields. The limits are chosen to fit what Codex
// sends (codes, flags, short ids) and nothing larger.

const (
	maxCountryBytes   = 8
	maxShortNames     = 16
	maxShortNameBytes = 64
	maxScalarMembers  = 16
	maxStringMembers  = 32
	maxStringBytes    = 512
)

// shapeSpec is one bounded shape.
type shapeSpec struct {
	container   kind // kindString, kindArray or kindObject
	maxItems    int  // members or items
	maxBytes    int  // of each string
	strings     bool // values must be strings
	lettersOnly bool
	// nameOnly: a string must be 1 or more of a-z, 0-9, _ and -, and must not
	// equal or start with a server-side tool prefix (review of C88, S3).
	nameOnly bool
	nullOK   bool // with strings: null is allowed too
}

var shapeChecks = map[string]shapeSpec{
	checkCountry:      {container: kindString, maxBytes: maxCountryBytes, lettersOnly: true},
	checkShortNames:   {container: kindArray, maxItems: maxShortNames, maxBytes: maxShortNameBytes, strings: true, nameOnly: true},
	checkScalarObject: {container: kindObject, maxItems: maxScalarMembers, maxBytes: maxStringBytes},
	checkStringObject: {container: kindObject, maxItems: maxStringMembers, maxBytes: maxStringBytes, strings: true},
}

// scalarOK reports whether a member value of kind k (text s when a string)
// fits the shape.
// denied holds the server-side tool prefixes of the schema.
func (sh shapeSpec) scalarOK(k kind, s []byte, denied []string) bool {
	switch k {
	case kindString:
		return len(s) <= sh.maxBytes && (!sh.lettersOnly || letters(string(s))) &&
			(!sh.nameOnly || (len(s) > 0 && nameChars(s) && !hasPrefix(denied, s)))
	case kindNull:
		return !sh.strings || sh.nullOK
	case kindBool, kindNumber:
		return !sh.strings
	}
	return false
}

func nameChars(s []byte) bool {
	for _, c := range s {
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

// memberString is the shape of a listed item member that is not type,
// content or tools: a string of at most maxMemberStringBytes, or null
// (review of C88, R1).
var memberString = shapeSpec{maxBytes: maxMemberStringBytes, strings: true, nullOK: true}

const maxMemberStringBytes = 256 << 10

// shapeValue reads one value and reports whether it fits sh as a member
// value or an array item. A string is read whole up to one byte past the
// limit, so an escaped string cannot pass by being cut short.
func (c *checker) shapeValue(sh shapeSpec) (bool, error) {
	k, err := c.peek()
	if err != nil {
		return false, err
	}
	if k != kindString {
		return sh.scalarOK(k, nil, c.sc.responseTools.denied), c.skip()
	}
	out, esc, start, err := c.str(nil, sh.maxBytes+1)
	if err != nil {
		return false, err
	}
	if !esc {
		out = c.data[start : c.pos-1]
	}
	return sh.scalarOK(kindString, out, c.sc.responseTools.denied), nil
}

// shape checks a value of kind k against sh. The current path names the
// field.
func (c *checker) shape(sh shapeSpec, k kind) (Result, error) {
	if k != sh.container {
		return c.deny(ReasonWrongType, ""), c.skip()
	}
	switch k {
	case kindString:
		ok, err := c.shapeValue(sh)
		if err != nil {
			return Result{}, err
		}
		if !ok {
			return c.deny(ReasonWrongType, ""), nil
		}
		return allow(), nil
	case kindArray:
		return c.shapeArray(sh)
	}
	return c.shapeObject(sh)
}

func (c *checker) shapeArray(sh shapeSpec) (Result, error) {
	res := allow()
	empty, err := c.openArray()
	i := 0
	for more := !empty; more && err == nil; more, err = c.after(err, ']') {
		if !res.Allowed {
			err = c.skip()
			continue
		}
		if i >= sh.maxItems {
			res = c.deny(ReasonWrongType, "")
			err = c.skip()
			continue
		}
		var ok bool
		if ok, err = c.shapeValue(sh); err == nil && !ok {
			c.pushIndex(i)
			res = c.deny(ReasonWrongType, "")
			c.pop()
		}
		i++
	}
	if err != nil {
		return Result{}, err
	}
	return res, nil
}

func (c *checker) shapeObject(sh shapeSpec) (Result, error) {
	res := allow()
	empty, err := c.openObject()
	n := 0
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		if !res.Allowed {
			err = c.skip()
			continue
		}
		name := string(key)
		switch _, file := c.sc.input.fileKeyIndex[name]; {
		case file:
			res = c.deny(ReasonFileReference, "."+fieldName(name))
			err = c.skip()
		case n >= sh.maxItems:
			res = c.deny(ReasonWrongType, "")
			err = c.skip()
		default:
			var ok bool
			if ok, err = c.shapeValue(sh); err == nil && !ok {
				res = c.deny(ReasonWrongType, "."+fieldName(name))
			}
		}
		n++
	}
	if err != nil {
		return Result{}, err
	}
	return res, nil
}
