package modelcheck

// The metadata-tree check of client_metadata, stream_options and
// prompt_cache_options, and the program-tree check of access_programs (seen in
// real runs): Codex puts metadata there whose shape is not known. The value is
// a small tree: strings of at most 16 KiB, numbers, booleans, null, and
// objects or arrays nested at most maxMetaDepth levels below the field, each
// with at most maxMetaMembers members or items. The keys and strings of the
// whole tree add up to at most maxMetaBytes. At any depth a key is refused
// when it names a tool, a file, a connector, a server-side tool or
// server-side state, and an object whose type is a server-side tool is
// refused; names are compared normalized (names.go). In
// access_programs a string value that bannedKey refuses is refused too.
//
// On these fields. Numbers do not count towards the size;
// the lexer bounds them.

const (
	maxMetaDepth       = 3
	maxMetaMembers     = 64
	maxMetaStringBytes = 16 << 10
	maxMetaBytes       = 64 << 10
)

// metadataTree checks the value at the current position; the path names
// the field. The field's own member lists hold for its object only.
func (c *checker) metadataTree(f fieldSpec) (Result, error) {
	size := 0
	c.metaField = f
	res, err := c.metaValue(0, &size, f.check == checkProgramTree, false)
	if err != nil {
		return Result{}, err
	}
	if res.Allowed && size > maxMetaBytes {
		return c.deny(ReasonWrongType, ""), nil
	}
	return res, nil
}

// metaValue checks one value at depth (the field's own value is 0). typed
// says the value is the member type of an object. It reads the whole value
// even after a fault, and returns the first fault.
func (c *checker) metaValue(depth int, size *int, programs, typed bool) (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	switch k {
	case kindString:
		out, esc, start, err := c.str(nil, maxMetaStringBytes+1)
		if err != nil {
			return Result{}, err
		}
		if !esc {
			out = c.data[start : c.pos-1]
		}
		*size += len(out)
		switch {
		case len(out) > maxMetaStringBytes:
			return c.deny(ReasonWrongType, ""), nil
		case typed && c.sc.toolName(out):
			return c.deny(ReasonServerSideTool, ""), nil
		case programs && c.sc.bannedKey(out, true, false):
			return c.deny(ReasonServerSideTool, ""), nil
		}
		return allow(), nil
	case kindObject, kindArray:
		if depth > maxMetaDepth {
			return c.deny(ReasonWrongType, ""), c.skip()
		}
	default:
		return allow(), c.skip()
	}
	res := allow()
	n := 0
	if k == kindArray {
		empty, err := c.openArray()
		for more := !empty; more && err == nil; more, err = c.after(err, ']') {
			if !res.Allowed {
				err = c.skip()
				continue
			}
			if n >= maxMetaMembers {
				res, err = c.deny(ReasonWrongType, ""), c.skip()
				continue
			}
			c.pushIndex(n)
			res, err = c.metaValue(depth+1, size, programs, false)
			c.pop()
			n++
		}
		if err != nil {
			return Result{}, err
		}
		return res, nil
	}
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
		*size += len(key)
		switch {
		case c.sc.bannedKey(key, true, false) || (depth == 0 && !c.metaField.memberOK(key)):
			res, err = c.deny(ReasonUnknownField, "."+fieldName(string(key))), c.skip()
		case n >= maxMetaMembers:
			res, err = c.deny(ReasonWrongType, ""), c.skip()
		default:
			c.pushName(fieldName(string(key)))
			inner := depth + 1
			if depth == 0 && len(c.metaField.members) > 0 {
				inner = maxMetaDepth + 1 // no object or list in a listed member
			}
			res, err = c.metaValue(inner, size, programs, isTypeKey(key))
			c.pop()
		}
		n++
	}
	if err != nil {
		return Result{}, err
	}
	return res, nil
}

// memberOK reports whether the field's object may hold the member key.
func (f *fieldSpec) memberOK(key []byte) bool {
	return (len(f.members) == 0 || f.members[string(key)]) && !nameIn(f.denied, key)
}
