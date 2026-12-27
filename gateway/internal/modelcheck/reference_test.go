package modelcheck

import (
	"errors"
	"strings"
	"testing"
	"unicode/utf8"
)

// The tree-based checker of the first version, kept as a reference: the
// fuzz target and TestStreamMatchesReference compare it with CheckBody.

// refCheckBody checks a request body against the schema.
func (sc *Schema) refCheckBody(body []byte) Result {
	if len(body) > MaxBodyBytes {
		return deny(ReasonTooLarge, "")
	}
	if !utf8.Valid(body) {
		return deny(ReasonMalformed, "")
	}
	root, err := parse(body, bodyLimits)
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
	if root.kind != kindObject {
		return deny(ReasonWrongType, "body")
	}
	for i := range root.obj {
		m := &root.obj[i]
		if sc.deniedFields[m.key] {
			return deny(ReasonServerSideField, m.key)
		}
		f, ok := sc.fields[m.key]
		if !ok {
			return deny(ReasonUnknownField, fieldName(m.key))
		}
		if r := sc.refCheckField(m.key, f, &m.val); !r.Allowed {
			return r
		}
	}
	for _, name := range sc.fieldOrder {
		if sc.fields[name].required {
			if _, ok := root.field(name); !ok {
				return deny(ReasonMissingField, name)
			}
		}
	}
	return allow()
}

func (sc *Schema) refCheckField(name string, f fieldSpec, v *value) Result {
	if len(f.types) > 0 && !hasKind(f.types, v.kind) {
		return deny(ReasonWrongType, name)
	}
	if f.hasItems && v.kind == kindArray {
		for i := range v.arr {
			if v.arr[i].kind != f.items {
				return deny(ReasonWrongType, index(name, i))
			}
		}
	}
	if f.check == checkMetadataTree || f.check == checkProgramTree {
		if v.kind == kindNull {
			return allow()
		}
		if v.kind == kindObject {
			if r := sc.refMetaMembers(name, f, v); !r.Allowed {
				return r
			}
		}
		size := 0
		r := sc.refMeta(name, v, 0, &size, f.check == checkProgramTree)
		if r.Allowed && size > maxMetaBytes {
			return deny(ReasonWrongType, name)
		}
		return r
	}
	if sh, ok := shapeChecks[f.check]; ok {
		if v.kind == kindNull {
			return allow()
		}
		return sc.refShape(name, sh, v)
	}
	switch f.check {
	case checkMessages:
		return sc.refCheckMessages(name, v)
	case checkSystem:
		if v.kind == kindArray {
			return sc.refCheckBlocks(name, v.arr, sc.systemBlocks)
		}
		if v.kind != kindString {
			return deny(ReasonWrongType, name)
		}
	case checkTools:
		return sc.refCheckTools(name, v)
	case checkInput:
		if v.kind == kindArray {
			return sc.refCheckInput(name, v)
		}
		if v.kind != kindString {
			return deny(ReasonWrongType, name)
		}
	case checkInstructions:
		if v.kind != kindString {
			return deny(ReasonWrongType, name)
		}
	case checkResponseTools:
		return sc.refCheckResponseTools(name, v)
	}
	return allow()
}

func (sc *Schema) refCheckMessages(name string, v *value) Result {
	if v.kind != kindArray {
		return deny(ReasonWrongType, name)
	}
	for i := range v.arr {
		msg := &v.arr[i]
		at := index(name, i)
		if msg.kind != kindObject {
			return deny(ReasonWrongType, at)
		}
		if r := sc.refCheckFileKeys(at, msg); !r.Allowed {
			return r
		}
		content, ok := msg.field("content")
		if !ok {
			continue
		}
		switch content.kind {
		case kindString:
		case kindArray:
			if r := sc.refCheckBlocks(at+".content", content.arr, sc.blocksAllowed); !r.Allowed {
				return r
			}
		default:
			return deny(ReasonWrongType, at+".content")
		}
	}
	return allow()
}

// checkBlocks checks a list of content blocks. A denied type gets the
// server-side reason; any type outside allowed is denied too. Nested content
// (a tool_result, a search_result, a document with a content source) is
// checked with the same lists.
//
// On which block types may nest inside another. The same
// allowed list applies at every depth; the parser bounds the depth.
func (sc *Schema) refCheckBlocks(at string, blocks []value, allowed map[string]bool) Result {
	for i := range blocks {
		b := &blocks[i]
		bat := index(at, i)
		if b.kind != kindObject {
			return deny(ReasonWrongType, bat)
		}
		t, ok := b.field("type")
		if !ok || t.kind != kindString {
			return deny(ReasonWrongType, bat+".type")
		}
		if sc.blocksDenied[t.s] {
			return deny(ReasonServerSideBlock, bat+".type")
		}
		if !allowed[t.s] {
			return deny(ReasonUnknownBlock, bat+".type")
		}
		if r := sc.refCheckFileKeys(bat, b); !r.Allowed {
			return r
		}
		if src, ok := b.field("source"); ok {
			if r := sc.refCheckSource(bat+".source", src); !r.Allowed {
				return r
			}
		}
		if c, ok := b.field("content"); ok {
			switch c.kind {
			case kindString:
			case kindArray:
				if r := sc.refCheckBlocks(bat+".content", c.arr, sc.blocksAllowed); !r.Allowed {
					return r
				}
			default:
				return deny(ReasonWrongType, bat+".content")
			}
		}
	}
	return allow()
}

// checkSource denies a source that points at a file or a URL: only inline
// sources (base64, text, content) are allowed.
//
// A search_result block carries its source as a string (a
// citation label the API does not fetch), so a string source is allowed.
// Any other non-object source is denied.
func (sc *Schema) refCheckSource(at string, src *value) Result {
	if src.kind == kindString {
		return allow()
	}
	if src.kind != kindObject {
		return deny(ReasonWrongType, at)
	}
	t, ok := src.field("type")
	if !ok || t.kind != kindString {
		return deny(ReasonWrongType, at+".type")
	}
	if sc.fileSourceType[t.s] {
		return deny(ReasonFileReference, at+".type")
	}
	if r := sc.refCheckFileKeys(at, src); !r.Allowed {
		return r
	}
	if c, ok := src.field("content"); ok && c.kind == kindArray {
		return sc.refCheckBlocks(at+".content", c.arr, sc.blocksAllowed)
	}
	return allow()
}

func (sc *Schema) refCheckFileKeys(at string, o *value) Result {
	for _, k := range sc.fileKeys {
		if _, ok := o.field(k); ok {
			return deny(ReasonFileReference, at+"."+k)
		}
	}
	return allow()
}
func (sc *Schema) refCheckTools(name string, v *value) Result {
	if v.kind != kindArray {
		return deny(ReasonWrongType, name)
	}
	for i := range v.arr {
		tool := &v.arr[i]
		at := index(name, i)
		if tool.kind != kindObject {
			return deny(ReasonWrongType, at)
		}
		t, ok := tool.field("type")
		if !ok || (t.kind == kindString && sc.clientTools[t.s]) {
			continue
		}
		if t.kind != kindString {
			return deny(ReasonWrongType, at+".type")
		}
		if hasPrefix(sc.toolsDenied, []byte(t.s)) {
			return deny(ReasonServerSideTool, at+".type")
		}
		if !allowedTool(sc.toolsAllowed, []byte(t.s)) {
			return deny(ReasonUnknownTool, at+".type")
		}
	}
	return allow()
}

// sameResult reports whether the streaming check and the tree check of the
// first version give the same answer for body.
func sameResult(t testing.TB, sc *Schema, body []byte) {
	t.Helper()
	got, want := sc.CheckBody(body), sc.refCheckBody(body)
	if got != want {
		t.Fatalf("stream %+v, tree %+v, body %q", got, want, body)
	}
}

// TestStreamMatchesReference checks that the one-pass checker names the
// same fault as the tree checker, also for bodies with several faults.
func TestStreamMatchesReference(t *testing.T) {
	s := loadShipped(t)
	bodies := []string{validMessages, validCount, `{}`, `[]`, `"x"`, `{"model":"m"}`}
	for _, tc := range denyCases() {
		bodies = append(bodies, tc.body)
	}
	multi := []string{
		blockBody(`{"source":{"type":"file"},"content":[{"type":"web_fetch_tool_result"}],"file_id":"f","type":"image"}`),
		blockBody(`{"content":5,"source":{"type":"url"},"type":"document"}`),
		blockBody(`{"content":[{"type":"server_tool_use"}],"source":7,"type":"document"}`),
		blockBody(`{"type":"text","source":{"content":[{"type":"mystery"}],"type":"content","file_id":"x"}}`),
		blockBody(`{"type":"text","source":{"content":"s","type":"file"}}`),
		blockBody(`{"type":"` + strings.Repeat(`a`, 300) + `"}`),
		msgBody(`,"stop_sequences":[1,"a",2]`),
		msgBody(`,"tools":[{"type":"web_search_20250305"},5,{"type":7}]`),
		msgBody(`,"tools":[{"type":"bash_20250124","file_id":"x"},{"type":"web_search_1"}]`),
		`{"messages":[{"content":[{"type":"mystery"}]},7],"max_tokens":"x","model":"m"}`,
		`{"model":"m","max_tokens":1,"messages":[{"file_id":"a","content":[{"type":"mystery"}]}]}`,
		`{"container":1,"mcp_servers":[],"model":"m"}`,
		`{"mcp_servers":[],"container":1}`,
		`{"model":"m","max_tokens":1,"messages":[],"system":[{"type":"text","content":[{"type":"image","source":{"type":"url"}}]}]}`,
		`{"model":"m","max_tokens":1,"messages":[{"role":"user","content":[{"type":"text"}]}],"container":1,"x":[`,
		`{"model":"m","max_tokens":1,"messages":[{"content":[{"type":"server_tool_use"}]}]} x`,
	}
	bodies = append(bodies, multi...)
	for _, id := range s.IDs() {
		sc := s.Schema(id)
		for _, b := range bodies {
			sameResult(t, sc, []byte(b))
			// Every prefix of a body: each cut is a syntax fault somewhere.
			if len(b) < 600 {
				for i := range len(b) {
					sameResult(t, sc, []byte(b[:i]))
				}
			}
		}
	}
}

// The tree checks of the Responses schema, for the comparison with
// responses.go.

func (sc *Schema) refCheckInput(name string, v *value) Result {
	in := &sc.input
	for i := range v.arr {
		it := &v.arr[i]
		at := index(name, i)
		if it.kind != kindObject {
			return deny(ReasonWrongType, at)
		}
		t := typeInfoOf(true, itemMessage, in.itemsDenied, in.items)
		t.memberList = in.memberIndex[itemMessage]
		if tv, ok := it.field("type"); ok {
			t = typeInfoOf(tv.kind == kindString, tv.s, in.itemsDenied, in.items)
			if tv.kind == kindString {
				t.memberList = in.memberIndex[tv.s]
				t.flat = in.flat[tv.s]
			}
		}
		switch {
		case !t.isString:
			return deny(ReasonWrongType, at+".type")
		case t.denied:
			return deny(ReasonServerSideBlock, at+".type")
		case !t.allowed:
			return deny(ReasonUnknownBlock, at+".type")
		}
		if r := sc.refInputFileKeys(at, it); !r.Allowed {
			return r
		}
		tools, hasTools := it.field("tools")
		if hasTools && !t.carriesTools {
			return deny(ReasonUnknownField, at+".tools")
		}
		if t.memberList > 0 {
			for _, m := range it.obj {
				if !in.memberSets[t.memberList-1][m.key] {
					return deny(ReasonUnknownField, at+"."+fieldName(m.key))
				}
			}
			for _, m := range it.obj {
				if t.flat {
					break // The execution below and the flat rule below checks the values.
				}
				switch m.key {
				case "type", "role", "content", "tools":
					continue
				}
				ok := m.val.kind == kindNull
				if m.val.kind == kindString {
					ok = memberString.scalarOK(kindString, []byte(m.val.s), nil)
				}
				if !ok {
					return deny(ReasonWrongType, at+"."+fieldName(m.key))
				}
			}
		}
		if t.clientOnly {
			if r := refExecution(at, it, ReasonServerSideBlock); !r.Allowed {
				return r
			}
		}
		if t.flat {
			if _, ok := it.field("output"); ok {
				return deny(ReasonUnknownField, at+".output")
			}
			for _, m := range it.obj {
				switch m.key {
				case "type", "role", "content", "tools": // tools are checked below
					continue
				}
				if r := sc.refFlatMember(at, m); !r.Allowed {
					return r
				}
			}
		}
		if t.memberList > 0 || t.flat {
			if role, ok := it.field("role"); ok {
				if role.kind != kindString {
					return deny(ReasonWrongType, at+".role")
				}
				if !in.roles[role.s] {
					return deny(ReasonUnknownRole, at+".role")
				}
			}
		}
		if t.message {
			role, ok := it.field("role")
			if !ok || role.kind != kindString {
				return deny(ReasonWrongType, at+".role")
			}
			if !in.roles[role.s] {
				return deny(ReasonUnknownRole, at+".role")
			}
			if cv, ok := it.field("content"); ok && cv.kind == kindNull {
				return deny(ReasonWrongType, at+".content")
			}
		}
		if ov, ok := it.field("output"); ok && t.output && ov.kind == kindNull {
			return deny(ReasonWrongType, at+".output")
		}
		if r := sc.refCheckParts(at, it, "content"); !r.Allowed {
			return r
		}
		if r := sc.refCheckParts(at, it, "output"); !r.Allowed {
			return r
		}
		if t.carriesTools {
			if !hasTools {
				return deny(ReasonMissingField, at+".tools")
			}
			if r := sc.refCheckToolList(at+".tools", tools, false, true); !r.Allowed {
				return r
			}
		}
	}
	return allow()
}

func (sc *Schema) refInputFileKeys(at string, o *value) Result {
	for _, k := range sc.input.fileKeys {
		if _, ok := o.field(k); ok {
			return deny(ReasonFileReference, at+"."+k)
		}
	}
	return allow()
}

func (sc *Schema) refCheckParts(at string, o *value, key string) Result {
	v, ok := o.field(key)
	if !ok || v.kind == kindString || v.kind == kindNull {
		return allow()
	}
	at += "." + key
	if v.kind != kindArray {
		return deny(ReasonWrongType, at)
	}
	in := &sc.input
	for i := range v.arr {
		p := &v.arr[i]
		pat := index(at, i)
		if p.kind != kindObject {
			return deny(ReasonWrongType, pat)
		}
		tv, ok := p.field("type")
		if !ok || tv.kind != kindString {
			return deny(ReasonWrongType, pat+".type")
		}
		t := typeInfoOf(true, tv.s, in.partsDenied, in.parts)
		switch {
		case t.denied:
			return deny(ReasonServerSideBlock, pat+".type")
		case !t.allowed:
			return deny(ReasonUnknownBlock, pat+".type")
		}
		if r := sc.refInputFileKeys(pat, p); !r.Allowed {
			return r
		}
		if u, ok := p.field("image_url"); ok && t.image {
			if u.kind != kindString {
				return deny(ReasonWrongType, pat+".image_url")
			}
			if !inlineURL(in.urlSchemes, []byte(u.s)) {
				return deny(ReasonRemoteURL, pat+".image_url")
			}
		}
	}
	return allow()
}

func (sc *Schema) refCheckResponseTools(name string, v *value) Result {
	return sc.refCheckToolList(name, v, false, false)
}

// refExecution refuses an object whose execution is not the string client.
func refExecution(at string, o *value, serverSide Reason) Result {
	v, ok := o.field("execution")
	switch {
	case !ok:
		return deny(ReasonMissingField, at+".execution")
	case v.kind != kindString:
		return deny(ReasonWrongType, at+".execution")
	case v.s != "client":
		return deny(serverSide, at+".execution")
	}
	return allow()
}

func (sc *Schema) refCheckToolList(name string, v *value, inNamespace, inItem bool) Result {
	if v.kind != kindArray {
		return deny(ReasonWrongType, name)
	}
	rt := &sc.responseTools
	for i := range v.arr {
		tool := &v.arr[i]
		at := index(name, i)
		if tool.kind != kindObject {
			return deny(ReasonWrongType, at)
		}
		t, ok := tool.field("type")
		switch {
		case !ok || t.kind != kindString:
			return deny(ReasonWrongType, at+".type")
		case hasPrefix(rt.denied, []byte(t.s)):
			return deny(ReasonServerSideTool, at+".type")
		case !rt.types[t.s] || (t.s == toolNamespace && inNamespace) || (t.s == toolSearch && (inNamespace || inItem)):
			return deny(ReasonUnknownTool, at+".type")
		}
		if list := rt.toolIndex[t.s]; list > 0 {
			for _, m := range tool.obj {
				if rt.members[m.key].lists&(1<<(list-1)) == 0 {
					return deny(ReasonUnknownField, at+"."+fieldName(m.key))
				}
			}
		}
		if t.s == toolSearch {
			if r := refExecution(at, tool, ReasonServerSideTool); !r.Allowed {
				return r
			}
		}
		if t.s != toolNamespace {
			continue
		}
		inner, ok := tool.field("tools")
		if !ok {
			return deny(ReasonMissingField, at+".tools")
		}
		if r := sc.refCheckToolList(at+".tools", inner, true, inItem); !r.Allowed {
			return r
		}
	}
	return allow()
}

// refShape is the tree form of the bounded shapes of shapes.go.
func (sc *Schema) refShape(name string, sh shapeSpec, v *value) Result {
	if v.kind != sh.container {
		return deny(ReasonWrongType, name)
	}
	fits := func(x *value) bool {
		if x.kind == kindString {
			return sh.scalarOK(kindString, []byte(x.s), sc.responseTools.denied)
		}
		return sh.scalarOK(x.kind, nil, sc.responseTools.denied)
	}
	switch v.kind {
	case kindString:
		if !fits(v) {
			return deny(ReasonWrongType, name)
		}
	case kindArray:
		for i := range v.arr {
			if i >= sh.maxItems {
				return deny(ReasonWrongType, name)
			}
			if !fits(&v.arr[i]) {
				return deny(ReasonWrongType, index(name, i))
			}
		}
	case kindObject:
		for n, m := range v.obj {
			_, file := sc.input.fileKeyIndex[m.key]
			switch {
			case file:
				return deny(ReasonFileReference, name+"."+fieldName(m.key))
			case n >= sh.maxItems:
				return deny(ReasonWrongType, name)
			case !fits(&m.val):
				return deny(ReasonWrongType, name+"."+fieldName(m.key))
			}
		}
	}
	return allow()
}

// refFlatMember is the tree form of the flat rule of flat.go.
func (sc *Schema) refFlatMember(at string, m member) Result {
	name := at + "." + fieldName(m.key)
	switch {
	case sc.bannedKey([]byte(m.key), false, true):
		return deny(ReasonUnknownField, name)
	case !flatKindOK(flatKindOf([]byte(m.key)), m.val.kind):
		return deny(ReasonWrongType, name)
	case m.val.kind == kindString:
		if !flatTop.scalarOK(kindString, []byte(m.val.s), nil) {
			return deny(ReasonWrongType, name)
		}
		return allow()
	case m.val.kind != kindObject:
		if !flatTop.scalarOK(m.val.kind, nil, nil) {
			return deny(ReasonWrongType, name)
		}
		return allow()
	}
	for n, in := range m.val.obj {
		at := name + "." + fieldName(in.key)
		switch {
		case sc.bannedKey([]byte(in.key), false, true) || !sc.input.reasoningOK([]byte(m.key), []byte(in.key)):
			return deny(ReasonUnknownField, at)
		case n >= maxFlatMembers:
			return deny(ReasonWrongType, name)
		case in.val.kind != kindString:
			if !flatNested.scalarOK(in.val.kind, nil, nil) {
				return deny(ReasonWrongType, at)
			}
		case len(in.val.s) > maxFlatValueBytes:
			return deny(ReasonWrongType, at)
		case isTypeKey([]byte(in.key)) && sc.toolName([]byte(in.val.s)):
			return deny(ReasonServerSideTool, at)
		}
	}
	return allow()
}

// refMetaMembers applies the field's own member lists. Up to the first fault it
// also looks for the faults of refMeta, so that the first one in the body wins.
func (sc *Schema) refMetaMembers(at string, f fieldSpec, v *value) Result {
	size := 0
	for n, m := range v.obj {
		name := at + "." + fieldName(m.key)
		if n >= maxMetaMembers {
			return allow() // refMeta names this fault
		}
		if !f.memberOK([]byte(m.key)) {
			return deny(ReasonUnknownField, name)
		}
		if len(f.members) > 0 && (m.val.kind == kindObject || m.val.kind == kindArray) {
			return deny(ReasonWrongType, name)
		}
		if r := sc.refMetaTyped(name, &m.val, 1, &size, false, isTypeKey([]byte(m.key))); !r.Allowed || sc.bannedKey([]byte(m.key), true, false) {
			return allow()
		}
	}
	return allow()
}

// refMeta is the tree form of metadata.go. Its size counting stops at the
// first fault, as the streaming check's does.
func (sc *Schema) refMeta(at string, v *value, depth int, size *int, programs bool) Result {
	return sc.refMetaTyped(at, v, depth, size, programs, false)
}

func (sc *Schema) refMetaTyped(at string, v *value, depth int, size *int, programs, typed bool) Result {
	switch v.kind {
	case kindString:
		*size += len(v.s)
		switch {
		case len(v.s) > maxMetaStringBytes:
			return deny(ReasonWrongType, at)
		case typed && sc.toolName([]byte(v.s)):
			return deny(ReasonServerSideTool, at)
		case programs && sc.bannedKey([]byte(v.s), true, false):
			return deny(ReasonServerSideTool, at)
		}
		return allow()
	case kindObject, kindArray:
		if depth > maxMetaDepth {
			return deny(ReasonWrongType, at)
		}
	default:
		return allow()
	}
	if v.kind == kindArray {
		for i := range v.arr {
			if i >= maxMetaMembers {
				return deny(ReasonWrongType, at)
			}
			if r := sc.refMetaTyped(index(at, i), &v.arr[i], depth+1, size, programs, false); !r.Allowed {
				return r
			}
		}
		return allow()
	}
	for n, m := range v.obj {
		*size += len(m.key)
		switch {
		case sc.bannedKey([]byte(m.key), true, false):
			return deny(ReasonUnknownField, at+"."+fieldName(m.key))
		case n >= maxMetaMembers:
			return deny(ReasonWrongType, at)
		}
		if r := sc.refMetaTyped(at+"."+fieldName(m.key), &m.val, depth+1, size, programs, isTypeKey([]byte(m.key))); !r.Allowed {
			return r
		}
	}
	return allow()
}
