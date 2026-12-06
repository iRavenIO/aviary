package anthropic

import (
	"bytes"
	"sort"
	"strings"

	"gitlab.com/koushamad/aviary/gateway/internal/streamread"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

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
	// mcp holds the MCP tool definitions by server (amendment C44). Its
	// bytes always sum to mcpTools.
	mcp map[string]*wire.MCPServer
}

// MCP server groups of a request (amendment C44).
const (
	// mcpOther is the fixed group of the names that are not kept and of the
	// groups beyond MaxMCPServers.
	mcpOther = "other"
	// maxMCPTracked bounds the groups held while a request is read; a new
	// name over it counts under mcpOther. Without it a request of many
	// tiny definitions could hold hundreds of thousands of names.
	maxMCPTracked = 1024
	// mcpNameRead is how much of a tool's name is read: the prefix, a
	// server name of the longest kept length and the "__" after it.
	mcpNameRead = len(mcpPrefix) + wire.MaxMCPServerNameBytes + 2
)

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
	l.Depth = 1
	err := l.Array(func(int) error {
		span, err := l.Raw()
		if err != nil {
			return err
		}
		server, mcp, err := toolIsMCP(span, l.Depth)
		if err != nil {
			return err
		}
		if mcp {
			s.add(&s.mcpTools, len(span))
			s.mcpGroup(server, len(span))
		} else {
			s.add(&s.tools, len(span))
		}
		return nil
	})
	if err == nil {
		err = l.End()
	}
	if err != nil {
		s.bad = true
	}
}

// toolIsMCP reads one tool definition and tells if its name has the MCP
// prefix, and if so the group of its server. A definition that is not an
// object, or whose name is missing or not a string, is an error. Only the
// first mcpNameRead bytes of the name are read.
func toolIsMCP(span []byte, depth int) (string, bool, error) {
	l := newLexer(span)
	l.Depth = depth
	var name []byte
	named := false
	err := l.Object(func(key string) error {
		if key != "name" {
			return l.Skip()
		}
		s, _, ok, err := l.Text(mcpNameRead)
		if err == nil && !ok {
			return streamread.ErrShape
		}
		name, named = s, ok
		return err
	})
	if err == nil {
		err = l.End()
	}
	if err == nil && !named {
		err = streamread.ErrShape
	}
	if err != nil {
		return "", false, err
	}
	if !bytes.HasPrefix(name, []byte(mcpPrefix)) {
		return "", false, nil
	}
	return mcpServer(name[len(mcpPrefix):]), true, nil
}

// mcpServer returns the group of an MCP tool from the part of its name after
// the prefix: the text before the next "__". A name with no next "__" in
// the bytes read (so also a server name over MaxMCPServerNameBytes) gives
// mcpOther: what follows the prefix could be a
// tool name, and no tool name reaches the event (amendment C44). A result
// that is empty or holds a byte other than an ASCII letter, a digit, "-" or
// "_" gives mcpOther too. Only the kept bytes are checked: nothing after the
// cut reaches the event.
func mcpServer(rest []byte) string {
	i := bytes.Index(rest, []byte("__"))
	if i < 0 {
		return mcpOther
	}
	rest = rest[:i]
	if len(rest) > wire.MaxMCPServerNameBytes {
		rest = rest[:wire.MaxMCPServerNameBytes]
	}
	if !wire.ValidMCPServerName(string(rest)) {
		return mcpOther
	}
	return string(rest)
}

// mcpGroup adds one tool definition of n bytes to the group of server.
func (s *reqSizes) mcpGroup(server string, n int) {
	if s.bad {
		return
	}
	if s.mcp == nil {
		s.mcp = map[string]*wire.MCPServer{}
	}
	g := s.mcp[server]
	if g == nil {
		if len(s.mcp) >= maxMCPTracked {
			server = mcpOther
			g = s.mcp[server]
		}
		if g == nil {
			g = &wire.MCPServer{Server: server}
			s.mcp[server] = g
		}
	}
	g.Tools++
	g.Bytes += int64(n)
}

// mcpServers returns at most wire.MaxMCPServers groups, the largest by
// bytes first (then by name), the rest summed into mcpOther; nil when the
// request has no MCP tool or its sizes are bad. The bytes sum to mcpTools.
func (s *reqSizes) mcpServers() []wire.MCPServer {
	if s == nil || s.bad || len(s.mcp) == 0 {
		return nil
	}
	var other wire.MCPServer
	named := make([]wire.MCPServer, 0, len(s.mcp))
	for name, g := range s.mcp {
		if name == mcpOther {
			other = *g
			continue
		}
		named = append(named, *g)
	}
	sortMCP(named)
	keep := wire.MaxMCPServers
	if other.Tools > 0 || len(named) > keep {
		keep-- // room for the group mcpOther
	}
	if len(named) > keep {
		for _, g := range named[keep:] {
			other.Tools += g.Tools
			other.Bytes += g.Bytes
		}
		named = named[:keep]
	}
	if other.Tools > 0 {
		other.Server = mcpOther
		named = append(named, other)
		sortMCP(named)
	}
	return named
}

func sortMCP(list []wire.MCPServer) {
	sort.Slice(list, func(i, j int) bool {
		if list[i].Bytes != list[j].Bytes {
			return list[i].Bytes > list[j].Bytes
		}
		return list[i].Server < list[j].Server
	})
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
