package anthropic

import "strings"

// The keys of the context split (ruling H5): the sizes in bytes of the parts
// of the request that led to an answer. They carry sizes only, never content
// or names. The app reads the same keys from TraceKeys.
const (
	keySystemPromptBytes = "systemPromptBytes"
	keyToolDefsBytes     = "toolDefsBytes"
	keyMcpToolDefsBytes  = "mcpToolDefsBytes"
	keyUserTextBytes     = "userTextBytes"
	keyAgentTextBytes    = "agentTextBytes"
	keyToolCallsBytes    = "toolCallsBytes"
	keyToolResultsBytes  = "toolResultsBytes"
	keyRemindersBytes    = "remindersBytes"
	keyOtherBytes        = "otherBytes"
)

// mcpPrefix starts the name of a tool that an MCP server gives the agent.
const mcpPrefix = "mcp__"

// reqSizes counts the parts of one request while the decoder reads it. It
// keeps no bytes. Each part counts the decoded text it stands for: a text
// block its text, a tool call its name and raw input, a tool result its
// text content without the joiners and "[type]" marks, a tool definition its
// raw JSON. The system prompt is its text blocks joined by a new line, without
// the client's billing line. A block of any other type (an image, a document,
// redacted thinking, a server tool block), in a message or inside a tool
// result, counts its raw JSON as other.
//
// The sum of all parts is bounded by MaxRequestBytes: a total above it means
// the count is wrong, and the request then gives no sizes at all.
type reqSizes struct {
	system, tools, mcpTools                                int64
	userText, agentText, toolCalls, toolResults, reminders int64
	other                                                  int64
	bad                                                    bool
}

// add adds n bytes to *dst. A negative n or a total over MaxRequestBytes
// marks the sizes bad; nothing can overflow since every value stays at or
// below MaxRequestBytes.
func (s *reqSizes) add(dst *int64, n int) {
	if s.bad {
		return
	}
	if n < 0 || int64(n) > MaxRequestBytes-s.total() {
		s.bad = true
		return
	}
	*dst += int64(n)
}

func (s *reqSizes) total() int64 {
	return s.system + s.tools + s.mcpTools + s.userText + s.agentText + s.toolCalls +
		s.toolResults + s.reminders + s.other
}

// isReminder tells if a text block is a reminder the harness added.
func isReminder(text []byte) bool {
	return strings.HasPrefix(strings.TrimLeft(string(text[:min(len(text), 64)]), " \t\r\n"), reminderPrefix)
}

// block counts one content block of a message with the given role.
func (s *reqSizes) block(role string, b *block) {
	switch b.typ {
	case "text":
		switch {
		case role == "assistant":
			s.add(&s.agentText, len(b.text))
		case role != "user" || isReminder(b.text):
			// A message of another role is text the harness adds, as
			// contextEvents shows it.
			s.add(&s.reminders, len(b.text))
		default:
			s.add(&s.userText, len(b.text))
		}
	case "thinking":
		s.add(&s.agentText, len(b.text))
	case "tool_use":
		s.add(&s.toolCalls, len(b.name))
		s.add(&s.toolCalls, len(b.input))
	case "tool_result":
		s.add(&s.toolResults, len(b.text)-b.marks)
		s.add(&s.other, b.inner)
	default:
		s.add(&s.other, len(b.span))
	}
}

// tools counts the tool definitions: raw is the value of the request's
// "tools" key. It must be an array of objects whose "name" is a string, or
// null; anything else marks the sizes bad. It reads the names into small
// bounded buffers and keeps nothing.
func (s *reqSizes) toolDefs(raw []byte) {
	if raw == nil || strings.TrimSpace(string(raw[:min(len(raw), 16)])) == "null" {
		return
	}
	l := newLexer(raw)
	l.depth = 1
	err := l.array(func(int) error {
		span, err := l.raw()
		if err != nil {
			return err
		}
		mcp, err := toolIsMCP(span, l.depth)
		if err != nil {
			return err
		}
		if mcp {
			s.add(&s.mcpTools, len(span))
		} else {
			s.add(&s.tools, len(span))
		}
		return nil
	})
	if err == nil {
		err = l.end()
	}
	if err != nil {
		s.bad = true
	}
}

// toolIsMCP reads one tool definition and tells if its name has the MCP
// prefix. A definition that is not an object, or whose name is missing or
// not a string, is an error.
func toolIsMCP(span []byte, depth int) (bool, error) {
	l := newLexer(span)
	l.depth = depth
	var name []byte
	named := false
	err := l.object(func(key string) error {
		if key != "name" {
			return l.skip()
		}
		s, _, ok, err := l.text(len(mcpPrefix))
		if err == nil && !ok {
			return errShape
		}
		name, named = s, ok
		return err
	})
	if err == nil {
		err = l.end()
	}
	if err == nil && !named {
		err = errShape
	}
	if err != nil {
		return false, err
	}
	return string(name) == mcpPrefix, nil
}

// put writes the sizes into the ints of an event, all of them or none.
func (s *reqSizes) put(ints map[string]int64) {
	if s == nil || s.bad {
		return
	}
	ints[keySystemPromptBytes] = s.system
	ints[keyToolDefsBytes] = s.tools
	ints[keyMcpToolDefsBytes] = s.mcpTools
	ints[keyUserTextBytes] = s.userText
	ints[keyAgentTextBytes] = s.agentText
	ints[keyToolCallsBytes] = s.toolCalls
	ints[keyToolResultsBytes] = s.toolResults
	ints[keyRemindersBytes] = s.reminders
	ints[keyOtherBytes] = s.other
}
