package modelcheck

// The flat rule for item types of flatItemTypes: Codex sends
// settings on a configuration_update item whose members are not known, so
// there is no member list. Instead, every member other than type, role and
// content (checked as for other items) must be a scalar or a flat object of
// scalars. No array and no nesting, so no tool list, file or part hides in
// it. At either level a key is refused when it names a tool, a file or a
// connector (bannedNames), a server-side tool, or a request-level setting
// (requestNames), all compared normalized (names.go). An
// object whose type is a server-side tool is refused. id is a string or
// null, model a string, reasoning a flat object or null.
//
// On configuration_update. The limits fit settings and
// instruction text and nothing larger.

const (
	maxFlatMembers     = 32
	maxFlatValueBytes  = 4 << 10
	maxFlatStringBytes = maxMemberStringBytes
)

var (
	flatTop    = shapeSpec{maxBytes: maxFlatStringBytes}
	flatNested = shapeSpec{maxBytes: maxFlatValueBytes}
)

// flatKind is what the flat rule requires of the value of a named member.
type flatKind uint8

const (
	flatAny    flatKind = iota // a scalar or a flat object
	flatString                 // a string (model)
	flatIDKind                 // a string or null (id)
	flatObject                 // a flat object or null (reasoning)
)

func flatKindOf(key []byte) flatKind {
	var buf [maxNormBytes]byte
	b, cut := norm(&buf, key)
	switch {
	case cut:
		return flatAny
	case string(key) == "id":
		return flatIDKind
	case string(b) == "model":
		return flatString
	case string(b) == "reasoning":
		return flatObject
	}
	return flatAny
}

// flatKindOK reports whether a value of kind k fits fk.
func flatKindOK(fk flatKind, k kind) bool {
	switch fk {
	case flatString:
		return k == kindString
	case flatIDKind:
		return k == kindString || k == kindNull
	case flatObject:
		return k == kindObject || k == kindNull
	}
	return true
}

// flatMember reads the value of member key of an item. strOK reports
// whether it is a string of at most maxMemberStringBytes or null (the rule
// of listed item types); bad is the flat rule's result, with the path of the
// fault.
func (c *checker) flatMember(key []byte) (strOK bool, bad Result, err error) {
	bad = allow()
	name := key
	if c.sc.bannedKey(key, false, true) {
		bad = c.deny(ReasonUnknownField, "."+fieldName(string(key)))
	}
	k, err := c.peek()
	if err != nil {
		return false, Result{}, err
	}
	fk := flatKindOf(key)
	if bad.Allowed && !flatKindOK(fk, k) {
		bad = c.deny(ReasonWrongType, "."+fieldName(string(key)))
	}
	if k != kindObject {
		var ok bool
		if ok, err = c.shapeValue(flatTop); err != nil {
			return false, Result{}, err
		}
		strOK = ok && (k == kindString || k == kindNull)
		if bad.Allowed && !ok {
			bad = c.deny(ReasonWrongType, "."+fieldName(string(key)))
		}
		return strOK, bad, nil
	}
	if !bad.Allowed {
		return false, bad, c.skip()
	}
	empty, err := c.openObject()
	n := 0
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var inner []byte
		if inner, err = c.key(); err != nil {
			return false, Result{}, err
		}
		if !bad.Allowed {
			err = c.skip()
			continue
		}
		switch {
		case c.sc.bannedKey(inner, false, true) || !c.sc.input.reasoningOK(name, inner):
			bad = c.deny(ReasonUnknownField, "."+fieldName(string(name))+"."+fieldName(string(inner)))
			err = c.skip()
		case n >= maxFlatMembers:
			bad = c.deny(ReasonWrongType, "."+fieldName(string(name)))
			err = c.skip()
		default:
			bad, err = c.flatNestedValue(name, inner)
		}
		n++
	}
	if err != nil {
		return false, Result{}, err
	}
	return false, bad, nil
}

// flatNestedValue checks one value of a flat object: a scalar of the nested
// limits, and not a server-side tool when the key is type.
func (c *checker) flatNestedValue(name, inner []byte) (Result, error) {
	path := func() string { return "." + fieldName(string(name)) + "." + fieldName(string(inner)) }
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	if k != kindString {
		if !flatNested.scalarOK(k, nil, nil) {
			return c.deny(ReasonWrongType, path()), c.skip()
		}
		return allow(), c.skip()
	}
	out, esc, start, err := c.str(nil, maxFlatValueBytes+1)
	if err != nil {
		return Result{}, err
	}
	if !esc {
		out = c.data[start : c.pos-1]
	}
	switch {
	case len(out) > maxFlatValueBytes:
		return c.deny(ReasonWrongType, path()), nil
	case isTypeKey(inner) && c.sc.toolName(out):
		return c.deny(ReasonServerSideTool, path()), nil
	}
	return allow(), nil
}

// reasoningOK reports whether a flat object named name may hold the member
// inner: reasoning holds only reasoningMembers, when the schema lists them.
func (in *inputSpec) reasoningOK(name, inner []byte) bool {
	return len(in.reasoning) == 0 || flatKindOf(name) != flatObject || in.reasoning[string(inner)]
}
