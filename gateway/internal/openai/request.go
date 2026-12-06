package openai

import (
	"strings"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/streamread"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Item types of the Responses input that the decoder knows (plan section 1.5,
// the input check of the request schema).
const (
	itemMessage          = "message"
	itemReasoning        = "reasoning"
	itemFunctionCall     = "function_call"
	itemFunctionOutput   = "function_call_output"
	itemCustomCall       = "custom_tool_call"
	itemCustomOutput     = "custom_tool_call_output"
	itemLocalShellCall   = "local_shell_call"
	itemLocalShellOutput = "local_shell_call_output"
)

// localShellTool is the tool name of a local_shell_call, which has none of
// its own.
const localShellTool = "local_shell"

// textPart is one part of a message or of a reasoning summary. A part that is
// not text has an empty text and only counts in the digest.
type textPart struct {
	typ     string
	text    []byte
	hasText bool // the part is text
}

// item is one input item of a request, or one output item of an answer.
type item struct {
	typ, role string
	callID    string
	name      string
	parts     []textPart
	args      []byte // function_call arguments, custom_tool_call input, local_shell_call action
	output    []byte // the output of a *_output item, as text
	known     bool
	digest    digest
	chain     digest
}

// isText reports whether a content part type carries text the trace shows.
func isText(typ string) bool {
	return typ == "input_text" || typ == "output_text" || typ == "refusal" || typ == "summary_text"
}

// readItem reads one item. depth is the nesting the item's object starts at
// inside the whole body. A reasoning item's encrypted_content is skipped by
// the lexer: it is never copied, hashed or written.
func readItem(span []byte, depth int) (*item, error) {
	it := &item{}
	var content, output, action, summary []byte
	var hasArgs bool
	var id string
	l := newLexer(span)
	l.Depth = depth
	err := l.Object(func(key string) error {
		var err error
		var s []byte
		var ok bool
		switch key {
		case "type":
			s, _, ok, err = l.Text(64)
			if err == nil && !ok {
				err = streamread.ErrShape
			}
			it.typ = string(s)
		case "role":
			s, _, ok, err = l.Text(32)
			if err == nil && !ok {
				err = streamread.ErrShape
			}
			it.role = string(s)
		case "call_id":
			s, _, _, err = l.Text(wire.MaxToolUseIDBytes + 1)
			it.callID = string(s)
		case "id":
			s, _, _, err = l.Text(wire.MaxToolUseIDBytes + 1)
			id = string(s)
		case "name":
			s, _, _, err = l.Text(200)
			it.name = string(s)
		case "arguments", "input":
			it.args, _, hasArgs, err = l.Text(-1)
		case "content":
			content, err = l.Raw()
		case "output":
			output, err = l.Raw()
		case "action":
			action, err = l.Raw()
		case "summary":
			summary, err = l.Raw()
		case "encrypted_content":
			// Never stored: skipped, not read into anything.
			err = l.Skip()
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	if err != nil {
		return nil, err
	}
	if it.typ == "" && it.role != "" {
		// An item with a role and no type is a message.
		it.typ = itemMessage
	}
	h := newItemHasher(it.typ, it.role)
	it.known = true
	switch it.typ {
	case itemMessage:
		switch it.role {
		case "user", "assistant", "system", "developer":
		default:
			it.known = false
		}
		def := "input_text"
		if it.role == "assistant" {
			def = "output_text"
		}
		if it.parts, err = readParts(content, depth+1, def, h); err != nil {
			return nil, err
		}
	case itemReasoning:
		if summary != nil {
			if it.parts, err = readParts(summary, depth+1, "summary_text", h); err != nil {
				return nil, err
			}
		}
	case itemFunctionCall, itemCustomCall:
		if !hasArgs {
			it.args = nil
		}
		h.field('C', []byte(it.callID))
		h.field('N', []byte(it.name))
		h.field('A', it.args)
	case itemLocalShellCall:
		if it.callID == "" {
			it.callID = id
		}
		it.name = localShellTool
		it.args = action
		h.field('C', []byte(it.callID))
		h.field('A', action)
	case itemFunctionOutput, itemCustomOutput, itemLocalShellOutput:
		if it.callID == "" && it.typ == itemLocalShellOutput {
			it.callID = id
		}
		if it.output, err = flatten(output, depth+1); err != nil {
			return nil, err
		}
		h.field('C', []byte(it.callID))
		h.field('R', it.output)
	default:
		it.known = false
	}
	if !it.known {
		s := sum(span)
		h.field('X', s[:])
	}
	it.digest = h.sum()
	return it, nil
}

// readParts reads a content value: a string (one part of type def) or an
// array of parts. Each part goes into the digest.
func readParts(span []byte, depth int, def string, h *itemHasher) ([]textPart, error) {
	if span == nil {
		return nil, nil
	}
	l := newLexer(span)
	l.Depth = depth
	c, err := l.Peek()
	if err != nil {
		return nil, err
	}
	var parts []textPart
	switch c {
	case '"':
		s, _, err := l.Str(-1)
		if err != nil {
			return nil, err
		}
		parts = append(parts, textPart{typ: def, text: s, hasText: true})
	case 'n':
		if err := l.Word("null"); err != nil {
			return nil, err
		}
	case '[':
		err = l.Array(func(int) error {
			raw, err := l.Raw()
			if err != nil {
				return err
			}
			p, err := readPart(raw, depth+1)
			if err != nil {
				return err
			}
			parts = append(parts, p)
			return nil
		})
		if err != nil {
			return nil, err
		}
	default:
		return nil, streamread.ErrShape
	}
	if err := l.End(); err != nil {
		return nil, err
	}
	for _, p := range parts {
		h.field('P', []byte(p.typ))
		if p.hasText {
			h.field('T', p.text)
		}
	}
	return parts, nil
}

// readPart reads one content part. Only its type and, for a text part, its
// text are kept; a part that is not text goes into the digest by its type.
func readPart(span []byte, depth int) (textPart, error) {
	var p textPart
	var text []byte
	var hasText bool
	l := newLexer(span)
	l.Depth = depth
	err := l.Object(func(key string) error {
		var err error
		switch key {
		case "type":
			var s []byte
			s, _, _, err = l.Text(64)
			p.typ = string(s)
		case "text":
			text, _, hasText, err = l.Text(-1)
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	if err != nil {
		return p, err
	}
	if isText(p.typ) && hasText {
		p.text, p.hasText = text, true
	}
	return p, nil
}

// flatten turns the output of a tool result into text: a string as it is, an
// array of parts as their texts joined by newlines, with "[type]" for a part
// that is not text.
func flatten(span []byte, depth int) ([]byte, error) {
	if span == nil {
		return nil, nil
	}
	h := newItemHasher("", "")
	parts, err := readParts(span, depth, "input_text", h)
	if err != nil {
		return nil, err
	}
	var out []byte
	for i, p := range parts {
		if i > 0 {
			out = append(out, '\n')
		}
		if p.hasText {
			out = append(out, p.text...)
		} else {
			out = append(out, '[')
			out = append(out, p.typ...)
			out = append(out, ']')
		}
	}
	return out, nil
}

// joinText joins the text parts of an item with newlines.
func joinText(parts []textPart) []byte {
	var out []byte
	for _, p := range parts {
		if !p.hasText || len(p.text) == 0 {
			continue
		}
		if len(out) > 0 {
			out = append(out, '\n')
		}
		out = append(out, p.text...)
	}
	return out
}

func nonEmptyList(raw []byte) bool {
	t := strings.TrimSpace(string(raw))
	if !strings.HasPrefix(t, "[") {
		return false
	}
	return strings.TrimSpace(t[1:]) != "]"
}

type reqParts struct {
	instructions []byte
	input        []byte
	hasTools     bool
}

// readRequest reads the top level of a request body.
func readRequest(body []byte) (reqParts, error) {
	var p reqParts
	l := newLexer(body)
	err := l.Object(func(key string) error {
		var err error
		switch key {
		case "instructions":
			var ok bool
			c, perr := l.Peek()
			if perr != nil {
				return perr
			}
			if c == 'n' {
				return l.Word("null")
			}
			p.instructions, _, ok, err = l.Text(-1)
			if err == nil && !ok {
				err = streamread.ErrShape
			}
		case "input":
			p.input, err = l.Raw()
		case "tools":
			var raw []byte
			raw, err = l.Raw()
			p.hasTools = nonEmptyList(raw)
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	if err == nil && p.input == nil {
		err = streamread.ErrShape
	}
	return p, err
}

// readInput reads the input of a request: a string, which is one user
// message, or an array of items. Each item gets its chain hash.
func readInput(span []byte, base digest) ([]*item, error) {
	l := newLexer(span)
	l.Depth = 1
	c, err := l.Peek()
	if err != nil {
		return nil, err
	}
	var items []*item
	prev := base
	push := func(it *item) {
		it.chain = chainNext(prev, it.digest)
		prev = it.chain
		items = append(items, it)
	}
	if c == '"' {
		s, _, err := l.Str(-1)
		if err != nil {
			return nil, err
		}
		it := &item{typ: itemMessage, role: "user", known: true, parts: []textPart{{typ: "input_text", text: s, hasText: true}}}
		h := newItemHasher(itemMessage, "user")
		h.field('P', []byte("input_text"))
		h.field('T', s)
		it.digest = h.sum()
		push(it)
		return items, l.End()
	}
	err = l.Array(func(int) error {
		raw, err := l.Raw()
		if err != nil {
			return err
		}
		it, err := readItem(raw, 2)
		if err != nil {
			return err
		}
		push(it)
		return nil
	})
	if err == nil {
		err = l.End()
	}
	return items, err
}

func (c *Call) decodeRequest(at time.Time) {
	d := c.d
	p, err := readRequest(c.req)
	if err != nil {
		c.fail(wire.EventOriginRequest, "the request is not the JSON of a model request", at)
		return
	}
	sysSum := sum(p.instructions)
	items, err := readInput(p.input, chainBase(sysSum))
	if err != nil || len(items) == 0 {
		c.fail(wire.EventOriginRequest, "the input is not what a model request holds", at)
		return
	}
	c.side = !p.hasTools
	c.threadID = threadID(sysSum, items[0].digest)
	th, created := d.threadFor(c.threadID, c.side)
	c.th = th
	if created && !d.has(items[0].chain) && len(p.instructions) > 0 {
		c.systemPrompt(p.instructions, at)
	}
	for _, it := range items {
		if c.off {
			return
		}
		if d.has(it.chain) {
			continue
		}
		if !d.add(c, th, it.chain, at) {
			c.off = true
			return
		}
		c.itemEvents(it, created, at)
	}
}

func (c *Call) systemPrompt(text []byte, at time.Time) {
	c.send(ev{kind: wire.EventKindSystem, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
		summary: "System prompt", text: text, strs: kv("note", "system-prompt")}, at, false)
}

// itemEvents writes the events of a new input item. Items the agent got from
// an answer (assistant messages, reasoning and tool calls) are written only
// for a thread the decoder has not seen before: otherwise the answer wrote
// them already.
func (c *Call) itemEvents(it *item, created bool, at time.Time) {
	if !it.known {
		c.unknown(wire.EventOriginRequest, "an input item of a type the decoder does not know", at)
		return
	}
	switch it.typ {
	case itemMessage:
		switch it.role {
		case "user":
			for _, p := range it.parts {
				if !p.hasText || len(p.text) == 0 {
					continue
				}
				c.th.turn++
				c.send(ev{kind: wire.EventKindUser, origin: wire.EventOriginRequest, status: wire.EventStatusOK,
					summary: string(p.text), text: p.text}, at, false)
			}
		case "system", "developer":
			if t := joinText(it.parts); len(t) > 0 {
				c.systemPrompt(t, at)
			}
		case "assistant":
			if created {
				c.assistantParts(wire.EventOriginRequest, it.parts, "text", at)
			}
		}
	case itemReasoning:
		if created {
			c.assistantParts(wire.EventOriginRequest, it.parts, "thinking", at)
		}
	case itemFunctionCall, itemCustomCall, itemLocalShellCall:
		if created {
			c.toolCall(wire.EventOriginRequest, it.callID, it.name, it.args, at)
		}
	case itemFunctionOutput, itemCustomOutput, itemLocalShellOutput:
		c.toolResult(it.callID, it.output, at)
	}
}

// assistantParts writes one assistant event per text part.
func (c *Call) assistantParts(origin string, parts []textPart, kind string, at time.Time) {
	for _, p := range parts {
		if c.off {
			return
		}
		if !p.hasText || len(p.text) == 0 {
			continue
		}
		strs := kv("part", kind)
		if c.model != "" {
			strs["model"] = c.model
		}
		c.send(ev{kind: wire.EventKindAssistant, origin: origin, status: wire.EventStatusOK,
			summary: string(p.text), text: p.text, strs: strs}, at, false)
	}
}
