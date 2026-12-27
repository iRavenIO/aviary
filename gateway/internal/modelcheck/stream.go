package modelcheck

import (
	"errors"
	"strconv"
	"strings"
	"unicode/utf8"
)

// maxTypeBytes is the longest prefix of a "type" string with an escape that
// the checker decodes and keeps. Every name it is compared with is at most
// maxSchemaNameBytes, and a tool type at most that plus an eight-digit date,
// so a longer prefix decides nothing more. A type without an escape is
// compared in place and never copied.
const maxTypeBytes = 2 * maxSchemaNameBytes

// CheckBody checks a request body against the schema.
//
// The body is read in one pass. The checker keeps the path to
// the current value, the key sets of the open objects for the duplicate
// check, and for each open object only the few facts the schema asks about
// (its type, which file keys it has, the results of its nested content). A
// long string is scanned and not copied. Memory is therefore in proportion
// to the body, with a small constant, and no tree of the body is built.
//
// The result is the same as reading the whole body first and checking the
// tree: a body that is not strict JSON is malformed whatever else it holds,
// and among several faults the one named is the one the tree check names
// first (see TestStreamMatchesReference).
func (sc *Schema) CheckBody(body []byte) Result {
	if len(body) > MaxBodyBytes {
		return deny(ReasonTooLarge, "")
	}
	if !utf8.Valid(body) {
		return deny(ReasonMalformed, "")
	}
	c := &checker{sc: sc, lexer: newLexer(body, bodyLimits)}
	res, err := c.root()
	if err == nil {
		c.skipSpace()
		if c.pos != len(c.data) {
			err = errTrailing
		}
	}
	if err != nil {
		var dup *errDuplicateKey
		if errors.As(err, &dup) {
			return deny(ReasonDuplicateKey, fieldName(dup.key))
		}
		if errors.Is(err, errTooLarge) {
			return deny(ReasonTooLarge, "")
		}
		return deny(ReasonMalformed, "")
	}
	return res
}

// checker walks a body with a lexer and checks it against a schema. A
// method that checks a value always reads the whole value, also when it
// denies it, so that a later syntax fault is still found.
type checker struct {
	*lexer
	sc    *Schema
	path  []seg
	types [][]byte // per depth: buffer for a "type" string with an escape
	// inNamespace is set while the tools of a namespace tool are checked, so a namespace inside one is denied.
	inNamespace bool
	// inItem is set while the tools of an input item are checked, so a
	// tool_search, which may stand only at the top, is denied there.
	inItem    bool
	metaField fieldSpec // the field whose metadata tree is read
}

// seg is one step of the path to the current value: a name, or an index
// when idx >= 0.
type seg struct {
	name string
	idx  int
}

func (c *checker) pushName(name string) { c.path = append(c.path, seg{name: name, idx: -1}) }
func (c *checker) pushIndex(i int)      { c.path = append(c.path, seg{idx: i}) }
func (c *checker) pop()                 { c.path = c.path[:len(c.path)-1] }

// deny builds a denial whose field is the current path plus suffix. The path
// string is built only here, so an allowed body costs no path strings.
func (c *checker) deny(r Reason, suffix string) Result {
	var b strings.Builder
	for i, s := range c.path {
		switch {
		case s.idx >= 0:
			b.WriteByte('[')
			b.WriteString(strconv.Itoa(s.idx))
			b.WriteByte(']')
		case i > 0:
			b.WriteByte('.')
			b.WriteString(s.name)
		default:
			b.WriteString(s.name)
		}
	}
	b.WriteString(suffix)
	return deny(r, b.String())
}

// typeValue reads a string value that is to be compared with names. It
// returns the text in place when the string has no escape, and otherwise
// the first maxTypeBytes decoded bytes in a buffer of the current depth.
func (c *checker) typeValue() ([]byte, error) {
	for len(c.types) <= c.depth {
		c.types = append(c.types, nil)
	}
	out, esc, start, err := c.str(c.types[c.depth][:0], maxTypeBytes)
	if err != nil {
		return nil, err
	}
	if !esc {
		return c.data[start : c.pos-1], nil
	}
	c.types[c.depth] = out
	return out, nil
}

// typeField is what an object's "type" member held.
type typeField struct {
	present bool
	kind    kind
	s       []byte // the text when kind is string
}

func (c *checker) readType() (typeField, error) {
	k, err := c.peek()
	if err != nil {
		return typeField{}, err
	}
	t := typeField{present: true, kind: k}
	if k == kindString {
		t.s, err = c.typeValue()
		return t, err
	}
	return t, c.skip()
}

// fileKeys tracks the first file key, in the schema's order, that an object
// holds.
type fileKeys struct{ first int }

func (f *fileKeys) see(sc *Schema, key []byte) {
	if i, ok := sc.fileKeyIndex[string(key)]; ok && (f.first < 0 || i < f.first) {
		f.first = i
	}
}

func (c *checker) root() (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	if k != kindObject {
		return deny(ReasonWrongType, "body"), c.skip()
	}
	sc := c.sc
	res := allow()
	var present map[string]bool
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		if !res.Allowed {
			err = c.skip()
			continue
		}
		f, ok := sc.fields[string(key)]
		switch {
		case sc.deniedFields[string(key)]:
			res = deny(ReasonServerSideField, string(key))
			err = c.skip()
		case !ok:
			res = deny(ReasonUnknownField, fieldName(string(key)))
			err = c.skip()
		default:
			if f.required {
				if present == nil {
					present = make(map[string]bool)
				}
				present[f.name] = true
			}
			res, err = c.field(f)
		}
	}
	if err != nil {
		return Result{}, err
	}
	if res.Allowed {
		for _, name := range sc.fieldOrder {
			if sc.fields[name].required && !present[name] {
				return deny(ReasonMissingField, name), nil
			}
		}
	}
	return res, nil
}

// role says how the items of an array are checked.
type role uint8

const (
	roleNone role = iota
	roleMessage
	roleBlock
	roleTool
	roleInput        // an item of a Responses input (responses.go)
	rolePart         // a part of a Responses content or output
	roleResponseTool // a tool of a Responses request
)

func (c *checker) field(f fieldSpec) (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	c.pushName(f.name)
	defer c.pop()
	if len(f.types) > 0 && !hasKind(f.types, k) {
		return c.deny(ReasonWrongType, ""), c.skip()
	}
	r := roleNone
	var allowed map[string]bool
	switch f.check {
	case checkMessages:
		if k != kindArray {
			return c.deny(ReasonWrongType, ""), c.skip()
		}
		r = roleMessage
	case checkSystem:
		switch k {
		case kindArray:
			r, allowed = roleBlock, c.sc.systemBlocks
		case kindString:
		default:
			return c.deny(ReasonWrongType, ""), c.skip()
		}
	case checkTools:
		if k != kindArray {
			return c.deny(ReasonWrongType, ""), c.skip()
		}
		r = roleTool
	case checkInput:
		switch k {
		case kindArray:
			r = roleInput
		case kindString:
		default:
			return c.deny(ReasonWrongType, ""), c.skip()
		}
	case checkInstructions:
		if k != kindString {
			return c.deny(ReasonWrongType, ""), c.skip()
		}
	case checkResponseTools:
		if k != kindArray {
			return c.deny(ReasonWrongType, ""), c.skip()
		}
		r = roleResponseTool
	}
	if f.check == checkMetadataTree || f.check == checkProgramTree {
		if k == kindNull {
			return allow(), c.skip()
		}
		return c.metadataTree(f)
	}
	if shape, ok := shapeChecks[f.check]; ok {
		if k == kindNull {
			return allow(), c.skip()
		}
		return c.shape(shape, k)
	}
	if k != kindArray || (r == roleNone && !f.hasItems) {
		return allow(), c.skip()
	}
	return c.list(r, allowed, f.items, f.hasItems)
}

// list checks an array whose items have role r. With hasItem, every item
// must be of kind item; that fault is named before any other.
func (c *checker) list(r role, allowed map[string]bool, item kind, hasItem bool) (Result, error) {
	kindRes, res := allow(), allow()
	empty, err := c.openArray()
	i := 0
	for more := !empty; more && err == nil; more, err = c.after(err, ']') {
		if i >= c.lim.maxArray {
			return Result{}, errTooLong
		}
		var k kind
		if k, err = c.peek(); err != nil {
			return Result{}, err
		}
		c.pushIndex(i)
		if hasItem && kindRes.Allowed && k != item {
			kindRes = c.deny(ReasonWrongType, "")
		}
		if r == roleNone || !kindRes.Allowed || !res.Allowed {
			err = c.skip()
		} else {
			res, err = c.item(r, k, allowed)
		}
		c.pop()
		i++
	}
	if err != nil {
		return Result{}, err
	}
	if !kindRes.Allowed {
		return kindRes, nil
	}
	return res, nil
}

func (c *checker) item(r role, k kind, allowed map[string]bool) (Result, error) {
	if k != kindObject {
		return c.deny(ReasonWrongType, ""), c.skip()
	}
	switch r {
	case roleMessage:
		return c.message()
	case roleBlock:
		return c.block(allowed)
	case roleInput:
		return c.inputItem()
	case rolePart:
		return c.part()
	case roleResponseTool:
		return c.responseTool()
	default:
		return c.tool()
	}
}

// message checks one message: no file key, and content that is a string or
// a list of allowed blocks.
func (c *checker) message() (Result, error) {
	fk := fileKeys{first: -1}
	content := allow()
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		fk.see(c.sc, key)
		if string(key) == "content" {
			content, err = c.content(true)
		} else {
			err = c.skip()
		}
	}
	if err != nil {
		return Result{}, err
	}
	if fk.first >= 0 {
		return c.deny(ReasonFileReference, "."+c.sc.fileKeys[fk.first]), nil
	}
	return content, nil
}

// content checks a content member: a string, or a list of blocks from the
// allowed list. Any other kind is a wrong type when strict; in a source it is
// left alone.
func (c *checker) content(strict bool) (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	c.pushName("content")
	defer c.pop()
	switch {
	case k == kindArray:
		return c.list(roleBlock, c.sc.blocksAllowed, 0, false)
	case k == kindString || !strict:
		return allow(), c.skip()
	default:
		return c.deny(ReasonWrongType, ""), c.skip()
	}
}

// block checks one content block. A denied type gets the server-side reason;
// any type outside allowed is denied too. Nested content (a tool_result, a
// search_result, a document with a content source) is checked with the
// blocks allowed in messages.
//
// On which block types may nest inside another. The same
// allowed list applies at every depth; the lexer bounds the depth.
func (c *checker) block(allowed map[string]bool) (Result, error) {
	var t typeField
	fk := fileKeys{first: -1}
	src, content := allow(), allow()
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		fk.see(c.sc, key)
		switch string(key) {
		case "type":
			t, err = c.readType()
		case "source":
			src, err = c.source()
		case "content":
			content, err = c.content(true)
		default:
			err = c.skip()
		}
	}
	if err != nil {
		return Result{}, err
	}
	switch {
	case !t.present || t.kind != kindString:
		return c.deny(ReasonWrongType, ".type"), nil
	case c.sc.blocksDenied[string(t.s)]:
		return c.deny(ReasonServerSideBlock, ".type"), nil
	case !allowed[string(t.s)]:
		return c.deny(ReasonUnknownBlock, ".type"), nil
	case fk.first >= 0:
		return c.deny(ReasonFileReference, "."+c.sc.fileKeys[fk.first]), nil
	case !src.Allowed:
		return src, nil
	}
	return content, nil
}

// source denies a source that points at a file or a URL: only inline
// sources (base64, text, content) are allowed.
//
// A search_result block carries its source as a string (a
// citation label the API does not fetch), so a string source is allowed.
// Any other non-object source is denied.
func (c *checker) source() (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	c.pushName("source")
	defer c.pop()
	switch k {
	case kindString:
		return allow(), c.skip()
	case kindObject:
	default:
		return c.deny(ReasonWrongType, ""), c.skip()
	}
	var t typeField
	fk := fileKeys{first: -1}
	content := allow()
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		fk.see(c.sc, key)
		switch string(key) {
		case "type":
			t, err = c.readType()
		case "content":
			content, err = c.content(false)
		default:
			err = c.skip()
		}
	}
	if err != nil {
		return Result{}, err
	}
	switch {
	case !t.present || t.kind != kindString:
		return c.deny(ReasonWrongType, ".type"), nil
	case c.sc.fileSourceType[string(t.s)]:
		return c.deny(ReasonFileReference, ".type"), nil
	case fk.first >= 0:
		return c.deny(ReasonFileReference, "."+c.sc.fileKeys[fk.first]), nil
	}
	return content, nil
}

// tool allows a client tool (no type, or a client type such as custom) and
// a typed tool whose type is an allowed prefix and an eight-digit date. A
// denied prefix is a server-side tool; any other typed tool is denied.
func (c *checker) tool() (Result, error) {
	var t typeField
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		if string(key) == "type" {
			t, err = c.readType()
		} else {
			err = c.skip()
		}
	}
	if err != nil {
		return Result{}, err
	}
	sc := c.sc
	switch {
	case !t.present || (t.kind == kindString && sc.clientTools[string(t.s)]):
		return allow(), nil
	case t.kind != kindString:
		return c.deny(ReasonWrongType, ".type"), nil
	case hasPrefix(sc.toolsDenied, t.s):
		return c.deny(ReasonServerSideTool, ".type"), nil
	case !allowedTool(sc.toolsAllowed, t.s):
		return c.deny(ReasonUnknownTool, ".type"), nil
	}
	return allow(), nil
}
