package modelcheck

import (
	"fmt"
	"strings"
)

// The checks of the OpenAI Responses request schema (premium plan, phase F,
// section 1.5): input, instructions and responses-tools. As with the
// Anthropic checks, the logic is here and every list is data in the schema
// file, in the sections "input" and "responsesTools".
//
// The server-side tools of the Responses API (web search, file search, code
// interpreter, remote MCP, image generation, computer use) and remote inputs
// (an image by URL or file id, an input file, an item reference) let the
// model host reach the network or stored data for the VM, so they are denied.

// Reasons of the Responses checks.
const (
	ReasonUnknownRole Reason = "message role not allowed"
	ReasonRemoteURL   Reason = "remote URL"
)

// Item and part shapes the code knows. The lists that allow them are data.
const (
	itemMessage      = "message"
	itemExtraTools   = "additional_tools" // tools sent as an input item (amendment C89)
	toolNamespace    = "namespace"        // a group of tools (amendment C89)
	callOutputSuffix = "_call_output"
	partInputImage   = "input_image"
)

// inputSpec holds the lists of the input check.
type inputSpec struct {
	items        map[string]bool
	itemsDenied  map[string]bool
	roles        map[string]bool
	parts        map[string]bool
	partsDenied  map[string]bool
	fileKeys     []string
	fileKeyIndex map[string]int
	urlSchemes   []string // each with its colon, such as "data:"
}

// responseToolSpec holds the lists of the responses-tools check.
type responseToolSpec struct {
	types  map[string]bool
	denied []string // prefixes
}

func (s *Schema) readInput(top *obj) error {
	v, err := top.get("input", true)
	if err != nil {
		return err
	}
	o, err := newObj("schema.input", v)
	if err != nil {
		return err
	}
	lists := map[string][]string{}
	for _, k := range []struct {
		key      string
		required bool
	}{
		{"itemTypes", true}, {"deniedItemTypes", false}, {"messageRoles", true},
		{"contentParts", true}, {"deniedContentParts", false}, {"fileKeys", true},
		{"imageURLSchemes", true},
	} {
		if lists[k.key], err = o.names(k.key, k.required); err != nil {
			return err
		}
	}
	if err := o.done(); err != nil {
		return err
	}
	in := inputSpec{
		items:       toSet(lists["itemTypes"]),
		itemsDenied: toSet(lists["deniedItemTypes"]),
		roles:       toSet(lists["messageRoles"]),
		parts:       toSet(lists["contentParts"]),
		partsDenied: toSet(lists["deniedContentParts"]),
		fileKeys:    lists["fileKeys"],
	}
	for _, d := range lists["deniedItemTypes"] {
		if in.items[d] {
			return fmt.Errorf("schema.input: item type %q is both allowed and denied", d)
		}
	}
	for _, d := range lists["deniedContentParts"] {
		if in.parts[d] {
			return fmt.Errorf("schema.input: content part %q is both allowed and denied", d)
		}
	}
	in.fileKeyIndex = make(map[string]int, len(in.fileKeys))
	for i, k := range in.fileKeys {
		in.fileKeyIndex[k] = i
	}
	for _, sc := range lists["imageURLSchemes"] {
		in.urlSchemes = append(in.urlSchemes, sc+":")
	}
	s.input = in
	return nil
}

func (s *Schema) readResponseTools(top *obj) error {
	v, err := top.get("responsesTools", true)
	if err != nil {
		return err
	}
	o, err := newObj("schema.responsesTools", v)
	if err != nil {
		return err
	}
	types, err := o.names("types", true)
	if err != nil {
		return err
	}
	denied, err := o.names("deniedPrefixes", true)
	if err != nil {
		return err
	}
	if err := o.done(); err != nil {
		return err
	}
	for _, t := range types {
		for _, d := range denied {
			if strings.HasPrefix(t, d) {
				return fmt.Errorf("schema.responsesTools: type %q starts with denied prefix %q", t, d)
			}
		}
	}
	s.responseTools = responseToolSpec{types: toSet(types), denied: denied}
	return nil
}

// typeInfo is what the checks need to know of a "type" member. It is decided
// as soon as the member is read, because the lexer reuses the buffer of an
// escaped string for the next one at the same depth.
type typeInfo struct {
	present, isString bool
	denied, allowed   bool
	message, output   bool
	image             bool
	extraTools        bool
}

// urlInfo is what the part check needs to know of an image_url member.
type urlInfo struct {
	present, isString, inline bool
}

func (c *checker) readTypeInfo(denied, allowed map[string]bool) (typeInfo, error) {
	t, err := c.readType()
	if err != nil {
		return typeInfo{}, err
	}
	return typeInfoOf(t.kind == kindString, string(t.s), denied, allowed), nil
}

func typeInfoOf(isString bool, s string, denied, allowed map[string]bool) typeInfo {
	if !isString {
		return typeInfo{present: true}
	}
	return typeInfo{
		present: true, isString: true,
		denied: denied[s], allowed: allowed[s],
		message: s == itemMessage, output: strings.HasSuffix(s, callOutputSuffix),
		image:      s == partInputImage,
		extraTools: s == itemExtraTools,
	}
}

func inlineURL(schemes []string, s []byte) bool {
	return hasPrefix(schemes, s)
}

// seeFileKey tracks the first file key, in the schema's order, of an object.
func (f *fileKeys) seeFileKey(index map[string]int, key []byte) {
	if i, ok := index[string(key)]; ok && (f.first < 0 || i < f.first) {
		f.first = i
	}
}

// inputItem checks one item of input. An item without a type is a message,
// as the Responses API reads it. Content and output are checked as parts
// while they are read, because the type may come after them; the result is
// used only for a message (content) or a call output (output). The tools
// member is checked as the top-level tools are, and its result is used only
// for an additional_tools item, which must have one (amendment C89).
func (c *checker) inputItem() (Result, error) {
	in := &c.sc.input
	t := typeInfo{}
	roleOK, rolePresent, roleString := false, false, false
	fk := fileKeys{first: -1}
	content, output := allow(), allow()
	tools, toolsSeen := allow(), false
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		fk.seeFileKey(in.fileKeyIndex, key)
		switch string(key) {
		case "type":
			t, err = c.readTypeInfo(in.itemsDenied, in.items)
		case "role":
			var r typeField
			r, err = c.readType()
			rolePresent, roleString = true, r.kind == kindString
			roleOK = roleString && in.roles[string(r.s)]
		case "content":
			content, err = c.parts("content")
		case "output":
			output, err = c.parts("output")
		case "tools":
			tools, err = c.itemTools()
			toolsSeen = true
		default:
			err = c.skip()
		}
	}
	if err != nil {
		return Result{}, err
	}
	if !t.present {
		t = typeInfoOf(true, itemMessage, in.itemsDenied, in.items)
	}
	if res := c.decideItem(t, rolePresent && roleString, roleOK, fk, content, output); !res.Allowed || !t.extraTools {
		return res, nil
	}
	if !toolsSeen {
		return c.deny(ReasonMissingField, ".tools"), nil
	}
	return tools, nil
}

// itemTools checks the tools member of an input item with the check of the
// top-level tools (responses-tools): an array of tools, each of an allowed
// type and none server-side.
func (c *checker) itemTools() (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	c.pushName("tools")
	defer c.pop()
	if k != kindArray {
		return c.deny(ReasonWrongType, ""), c.skip()
	}
	return c.list(roleResponseTool, nil, 0, false)
}

func (c *checker) decideItem(t typeInfo, roleString, roleOK bool, fk fileKeys, content, output Result) Result {
	in := &c.sc.input
	switch {
	case !t.isString:
		return c.deny(ReasonWrongType, ".type")
	case t.denied:
		return c.deny(ReasonServerSideBlock, ".type")
	case !t.allowed:
		return c.deny(ReasonUnknownBlock, ".type")
	case fk.first >= 0:
		return c.deny(ReasonFileReference, "."+in.fileKeys[fk.first])
	case t.message && !roleString:
		return c.deny(ReasonWrongType, ".role")
	case t.message && !roleOK:
		return c.deny(ReasonUnknownRole, ".role")
	case t.message:
		return content
	case t.output:
		return output
	}
	return allow()
}

// parts checks a content or output member: a string, or a list of parts.
func (c *checker) parts(name string) (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	c.pushName(name)
	defer c.pop()
	switch k {
	case kindArray:
		return c.list(rolePart, nil, 0, false)
	case kindString:
		return allow(), c.skip()
	default:
		return c.deny(ReasonWrongType, ""), c.skip()
	}
}

// part checks one content part. An input_image must carry its image inline,
// as a URL with one of the schema's schemes (data:).
func (c *checker) part() (Result, error) {
	in := &c.sc.input
	var t typeInfo
	var u urlInfo
	fk := fileKeys{first: -1}
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		fk.seeFileKey(in.fileKeyIndex, key)
		switch string(key) {
		case "type":
			t, err = c.readTypeInfo(in.partsDenied, in.parts)
		case "image_url":
			var v typeField
			v, err = c.readType()
			u = urlInfo{present: true, isString: v.kind == kindString}
			u.inline = u.isString && inlineURL(in.urlSchemes, v.s)
		default:
			err = c.skip()
		}
	}
	if err != nil {
		return Result{}, err
	}
	return c.decidePart(t, u, fk), nil
}

func (c *checker) decidePart(t typeInfo, u urlInfo, fk fileKeys) Result {
	switch {
	case !t.present || !t.isString:
		return c.deny(ReasonWrongType, ".type")
	case t.denied:
		return c.deny(ReasonServerSideBlock, ".type")
	case !t.allowed:
		return c.deny(ReasonUnknownBlock, ".type")
	case fk.first >= 0:
		return c.deny(ReasonFileReference, "."+c.sc.input.fileKeys[fk.first])
	case t.image && u.present && !u.isString:
		return c.deny(ReasonWrongType, ".image_url")
	case t.image && u.present && !u.inline:
		return c.deny(ReasonRemoteURL, ".image_url")
	}
	return allow()
}

// responseTool checks one tool of a Responses request. Every tool has a type;
// a denied prefix is a server-side tool and any type outside the list is
// denied too. A namespace (allowed only where the schema lists it, amendment
// C89) must hold a tools array whose entries pass this same check; a
// namespace inside a namespace is denied, so the nesting is one level only.
func (c *checker) responseTool() (Result, error) {
	rt := &c.sc.responseTools
	var t typeField
	var denied, allowed, namespace bool
	inner, innerSeen := allow(), false
	empty, err := c.openObject()
	for more := !empty; more && err == nil; more, err = c.after(err, '}') {
		var key []byte
		if key, err = c.key(); err != nil {
			return Result{}, err
		}
		switch {
		case string(key) == "type":
			if t, err = c.readType(); err == nil && t.kind == kindString {
				denied, allowed = hasPrefix(rt.denied, t.s), rt.types[string(t.s)]
				namespace = string(t.s) == toolNamespace
			}
		case string(key) == "tools" && !c.inNamespace:
			inner, err = c.namespaceTools()
			innerSeen = true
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
	case denied:
		return c.deny(ReasonServerSideTool, ".type"), nil
	case !allowed || (namespace && c.inNamespace):
		return c.deny(ReasonUnknownTool, ".type"), nil
	case namespace && !innerSeen:
		return c.deny(ReasonMissingField, ".tools"), nil
	case namespace:
		return inner, nil
	}
	return allow(), nil
}

// namespaceTools checks the tools member of a tool. Its result is used only
// when the tool is a namespace.
func (c *checker) namespaceTools() (Result, error) {
	k, err := c.peek()
	if err != nil {
		return Result{}, err
	}
	c.pushName("tools")
	defer c.pop()
	if k != kindArray {
		return c.deny(ReasonWrongType, ""), c.skip()
	}
	c.inNamespace = true
	defer func() { c.inNamespace = false }()
	return c.list(roleResponseTool, nil, 0, false)
}
