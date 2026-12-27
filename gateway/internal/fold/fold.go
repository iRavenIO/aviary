// Package fold replaces the finished turns of a model request with one
// digest message. It is pure: it reads a request body and
// returns a new one, and keeps no state.
//
// Every byte is untrusted: the body comes from the guest. The package reads
// it with the strict, bounded lexer of streamread and answers false on any
// doubt, so the caller forwards the original bytes. The new body
// is the old one with one byte range replaced: every other byte,
// in and outside the messages array, stays as it was.
package fold

import (
	"bytes"
	"crypto/sha256"
	"slices"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
	"github.com/iRavenIO/aviary/gateway/internal/streamread"
)

// MinKeepTurns is the number of last turns that are never folded.
const MinKeepTurns = 2

// Bounds of a body the fold reads; a larger one is forwarded as it is. They
// keep the cost of a fold small next to the request it saves.
const (
	// MaxBodyBytes is the largest body the fold reads.
	MaxBodyBytes = 4 << 20
	// MaxMessages is the most messages a body the fold reads may have.
	MaxMessages = 5000
)

// isReminder is the decoder's own rule (anthropic.IsReminder), so a turn
// starts at the same message for the fold and for the trace.
func isReminder(text []byte) bool { return anthropic.IsReminder(text) }

// limits are the decoder's JSON bounds (anthropic/limits.go).
var limits = streamread.Limits{
	MaxDepth:      anthropic.MaxDepth,
	MaxObjectKeys: anthropic.MaxObjectKeys,
	MaxKeyBytes:   anthropic.MaxKeyBytes,
}

// Message is one element of the messages array.
type Message struct {
	// Start and End are the byte range of the element in the body.
	Start, End int
	// Role is "user" or "assistant".
	Role string
	// ToolResult is true when the content has a tool_result block.
	ToolResult bool
	// UserText is true when the content has a non-empty text block that is
	// not a reminder (the decoder's rule for the start of a turn).
	UserText bool
	// TurnStart is true for a user message with UserText and no tool result.
	TurnStart bool

	uses    []string // tool_use ids, in order
	results []string // tool_result tool_use_ids, in order
	names   []string // tool_use names
	refs    []string // tool_name of each tool_reference in a tool result
}

// Layout is what Scan found in a body.
type Layout struct {
	// Start and End are the byte range of the messages array, from its '['
	// to just after its ']'.
	Start, End int
	// Messages are the elements, in order.
	Messages []Message
	// HasTools is true when the top-level tools is a non-empty array.
	HasTools bool

	size int
	sum  [sha256.Size]byte
}

// Stats describe one fold.
type Stats struct {
	// FoldedTurns is the number of turns the digest replaced.
	FoldedTurns int
	// FoldedMessages is the number of messages the digest replaced (k-1).
	FoldedMessages int
	// FoldedBytes is the number of bytes removed: old size minus new size.
	FoldedBytes int
	// DigestBytes is the size of the digest text, before JSON escaping.
	DigestBytes int
}

// offsetIn returns where sub starts in parent. sub must be a subslice of
// parent, and parent's capacity must equal its length. It answers false when
// that does not hold.
func offsetIn(parent, sub []byte) (int, bool) {
	if cap(parent) != len(parent) || len(sub) == 0 {
		return 0, false
	}
	off := len(parent) - cap(sub)
	if off < 0 || off+len(sub) > len(parent) || &parent[off] != &sub[0] {
		return 0, false
	}
	return off, true
}

// Scan finds the messages array of a request body and reads each element.
// It answers false for anything it does not understand.
func Scan(body []byte) (Layout, bool) {
	var l Layout
	if len(body) == 0 || len(body) > MaxBodyBytes {
		return l, false
	}
	data := body[:len(body):len(body)]
	lx := streamread.NewLexer(data, limits)
	var msgsSpan []byte
	var msgsDepth int
	err := lx.Object(func(key string) error {
		switch key {
		case "messages":
			msgsDepth = lx.Depth
			span, err := lx.Raw()
			if err != nil {
				return err
			}
			msgsSpan = span
		case "tools":
			span, err := lx.Raw()
			if err != nil {
				return err
			}
			l.HasTools = len(span) > 0 && span[0] == '[' && !isEmptyArray(span)
		default:
			return lx.Skip()
		}
		return nil
	})
	if err != nil || lx.End() != nil || msgsSpan == nil || msgsSpan[0] != '[' {
		return Layout{}, false
	}
	start, ok := offsetIn(data, msgsSpan)
	if !ok {
		return Layout{}, false
	}
	l.Start, l.End = start, start+len(msgsSpan)
	al := streamread.NewLexer(msgsSpan, limits)
	al.Depth = msgsDepth
	err = al.Array(func(i int) error {
		if i >= MaxMessages {
			return streamread.ErrShape
		}
		d := al.Depth
		span, err := al.Raw()
		if err != nil {
			return err
		}
		off, ok := offsetIn(data, span)
		if !ok {
			return streamread.ErrShape
		}
		m, ok := readMessage(span, d)
		if !ok {
			return streamread.ErrShape
		}
		m.Start, m.End = off, off+len(span)
		l.Messages = append(l.Messages, m)
		return nil
	})
	if err != nil || al.End() != nil {
		return Layout{}, false
	}
	l.size = len(body)
	l.sum = sha256.Sum256(body)
	return l, true
}

func isEmptyArray(span []byte) bool {
	return len(bytes.TrimSpace(span[1:len(span)-1])) == 0
}

// maxFields is the most keys one call of fields asks for.
const maxFields = 8

// fieldSet holds the raw values of the keys fields was asked for, in the
// order asked. It is a fixed array, not a map: fields runs once per message
// and block, so it should not allocate.
type fieldSet struct {
	want []string
	vals [maxFields][]byte
}

// get returns the raw value of key, or nil when the object did not have it.
func (f *fieldSet) get(key string) []byte {
	for i, k := range f.want {
		if k == key {
			return f.vals[i]
		}
	}
	return nil
}

// fields reads an object span and returns the raw values of the wanted keys
// (at most maxFields). Other keys are checked and skipped. depth is the
// nesting before the span.
func fields(span []byte, depth int, want ...string) (fieldSet, bool) {
	f := fieldSet{want: want}
	if len(want) > maxFields {
		return f, false
	}
	lx := streamread.NewLexer(span, limits)
	lx.Depth = depth
	err := lx.Object(func(key string) error {
		i := slices.Index(want, key)
		if i < 0 {
			return lx.Skip()
		}
		v, err := lx.Raw()
		if err != nil {
			return err
		}
		f.vals[i] = v
		return nil
	})
	if err != nil || lx.End() != nil {
		return fieldSet{}, false
	}
	return f, true
}

// str decodes a raw JSON string value, at most limit bytes (below 0 all).
// A string with no escape is its own bytes: it is returned as a part of raw,
// with no copy, after the same checks the lexer makes. The result must not
// be changed.
func str(raw []byte, limit int) ([]byte, bool) {
	if len(raw) == 0 || raw[0] != '"' {
		return nil, false
	}
	if len(raw) >= 2 && raw[len(raw)-1] == '"' {
		if inner := raw[1 : len(raw)-1]; plainString(inner) {
			if limit >= 0 && len(inner) > limit {
				inner = streamread.TrimPartial(inner[:limit])
			}
			return inner, true
		}
	}
	lx := streamread.NewLexer(raw, limits)
	s, _, err := lx.Str(limit)
	if err != nil || lx.End() != nil {
		return nil, false
	}
	return s, true
}

// plainString reports whether b is the inside of a JSON string that needs
// no decoding: valid UTF-8 with no quote, backslash or control character.
func plainString(b []byte) bool {
	for _, c := range b {
		if c < 0x20 || c == '"' || c == '\\' {
			return false
		}
	}
	return utf8.Valid(b)
}

// block is what the fold needs of one content block.
type block struct {
	typ   string
	text  []byte // text: the decoded text, at most textLimit bytes
	id    string // tool_use: id; tool_result: tool_use_id
	name  string // tool_use: the tool's name
	input []byte // tool_use: the raw input object

	content      []byte // tool_result: the raw content, or nil
	contentDepth int    // the nesting before content
}

// readMessage reads one element of the messages array. depth is the nesting
// before the element.
func readMessage(span []byte, depth int) (Message, bool) {
	var m Message
	if span[0] != '{' {
		return m, false
	}
	f, ok := fields(span, depth, "role", "content")
	if !ok || f.get("role") == nil || f.get("content") == nil {
		return m, false
	}
	role, ok := str(f.get("role"), 16)
	if !ok || (string(role) != "user" && string(role) != "assistant") {
		return m, false
	}
	m.Role = string(role)
	refsOK := true
	ok = eachBlock(f.get("content"), depth+1, 64, func(b block) {
		switch b.typ {
		case "text":
			if m.Role == "user" && len(b.text) > 0 && !isReminder(b.text) {
				m.UserText = true
			}
		case "tool_use":
			m.uses = append(m.uses, b.id)
			m.names = append(m.names, b.name)
		case "tool_result":
			m.ToolResult = true
			m.results = append(m.results, b.id)
			refs, rok := toolRefs(b.content, b.contentDepth)
			if !rok {
				refsOK = false
			}
			m.refs = append(m.refs, refs...)
		}
	})
	if !ok || !refsOK {
		return Message{}, false
	}
	m.TurnStart = m.Role == "user" && m.UserText && !m.ToolResult
	return m, true
}

// knownBlocks are the content block types the fold understands. Another
// type makes Scan answer false.
var knownBlocks = []string{"text", "thinking", "redacted_thinking", "tool_use", "tool_result", "image", "document"}

// eachBlock calls fn for each block of a content value: a string is one text
// block, an array holds block objects. depth is the nesting before content.
// textLimit bounds the decoded text kept per block.
func eachBlock(content []byte, depth, textLimit int, fn func(block)) bool {
	switch content[0] {
	case '"':
		s, ok := str(content, textLimit)
		if !ok {
			return false
		}
		fn(block{typ: "text", text: s})
		return true
	case '[':
	default:
		return false
	}
	lx := streamread.NewLexer(content, limits)
	lx.Depth = depth
	err := lx.Array(func(int) error {
		d := lx.Depth
		span, err := lx.Raw()
		if err != nil {
			return err
		}
		b, ok := readBlock(span, d, textLimit)
		if !ok {
			return streamread.ErrShape
		}
		fn(b)
		return nil
	})
	return err == nil && lx.End() == nil
}

func readBlock(span []byte, depth, textLimit int) (block, bool) {
	var b block
	if span[0] != '{' {
		return b, false
	}
	f, ok := fields(span, depth, "type", "text", "id", "name", "input", "tool_use_id", "content")
	if !ok || f.get("type") == nil {
		return b, false
	}
	typ, ok := str(f.get("type"), 32)
	if !ok || !slices.Contains(knownBlocks, string(typ)) {
		return b, false
	}
	b.typ = string(typ)
	switch b.typ {
	case "text":
		if f.get("text") == nil {
			return b, false
		}
		if b.text, ok = str(f.get("text"), textLimit); !ok {
			return b, false
		}
	case "tool_use":
		if f.get("id") == nil || f.get("name") == nil || f.get("input") == nil || f.get("input")[0] != '{' {
			return b, false
		}
		id, ok1 := str(f.get("id"), -1)
		name, ok2 := str(f.get("name"), 128)
		if !ok1 || !ok2 || len(id) == 0 {
			return b, false
		}
		b.id, b.name, b.input = string(id), string(name), f.get("input")
	case "tool_result":
		if f.get("tool_use_id") == nil {
			return b, false
		}
		id, ok := str(f.get("tool_use_id"), -1)
		if !ok || len(id) == 0 {
			return b, false
		}
		b.id = string(id)
		b.content, b.contentDepth = f.get("content"), depth+1
	}
	return b, true
}

// toolRefs returns the tool_name of each tool_reference block in a tool
// result's content. A tool_reference makes a deferred tool callable, so a
// fold must not remove one that a kept turn still needs.
func toolRefs(raw []byte, depth int) ([]string, bool) {
	if len(raw) == 0 || raw[0] != '[' {
		return nil, true
	}
	var out []string
	lx := streamread.NewLexer(raw, limits)
	lx.Depth = depth
	err := lx.Array(func(int) error {
		d := lx.Depth
		span, err := lx.Raw()
		if err != nil || span[0] != '{' {
			return err
		}
		f, ok := fields(span, d, "type", "tool_name")
		if !ok {
			return streamread.ErrShape
		}
		if typ, ok := str(f.get("type"), 32); !ok || string(typ) != "tool_reference" {
			return nil
		}
		if f.get("tool_name") == nil {
			return streamread.ErrShape
		}
		name, ok := str(f.get("tool_name"), 128)
		if !ok {
			return streamread.ErrShape
		}
		out = append(out, string(name))
		return nil
	})
	return out, err == nil && lx.End() == nil
}

// refsCut marks each k at which a fold would remove a tool_reference (from
// message 1 to k-1) for a tool that a message at k or later calls.
func refsCut(msgs []Message) []bool {
	firstRef := map[string]int{}
	lastUse := map[string]int{}
	for j, m := range msgs {
		if j >= 1 {
			for _, n := range m.refs {
				if _, ok := firstRef[n]; !ok {
					firstRef[n] = j
				}
			}
		}
		for _, n := range m.names {
			lastUse[n] = j
		}
	}
	cut := make([]bool, len(msgs)+1)
	for n, r := range firstRef {
		for k := r + 1; k <= lastUse[n] && k < len(cut); k++ {
			cut[k] = true
		}
	}
	return cut
}

// useBefore returns, for each message j, the lowest index of a tool_use that
// one of its tool results answers (the latest such tool_use before j), or -1
// when a result answers no earlier tool_use. A message without results gets
// len(msgs).
func useBefore(msgs []Message) []int {
	last := map[string]int{}
	out := make([]int, len(msgs))
	for j, m := range msgs {
		out[j] = len(msgs)
		for _, id := range m.results {
			u, ok := last[id]
			if !ok {
				u = -1
			}
			out[j] = min(out[j], u)
		}
		for _, id := range m.uses {
			last[id] = j
		}
	}
	return out
}

// Boundaries returns the allowed fold points k, in ascending
// order. Message k starts a turn, k is at least 2 so that at least one
// message is folded, at least keepTurns turns (never fewer than
// MinKeepTurns) start at k or later, and no tool result from k on answers a
// tool_use before k, and no tool_reference before k names a tool called
// from k on.
func Boundaries(l Layout, keepTurns int) []int {
	keepTurns = max(keepTurns, MinKeepTurns)
	msgs := l.Messages
	if len(msgs) == 0 || msgs[0].Role != "user" {
		return nil
	}
	// suffix minimum of useBefore: k is safe when every result from k on
	// answers a tool_use at k or later.
	ub := useBefore(msgs)
	suf := make([]int, len(msgs)+1)
	suf[len(msgs)] = len(msgs)
	for j := len(msgs) - 1; j >= 0; j-- {
		suf[j] = min(suf[j+1], ub[j])
	}
	cut := refsCut(msgs)
	turnsFrom := 0 // turn starts at index >= k
	var out []int
	for k := len(msgs) - 1; k >= 2; k-- {
		if !msgs[k].TurnStart {
			continue
		}
		turnsFrom++
		if turnsFrom >= keepTurns && suf[k] >= k && !cut[k] {
			out = append(out, k)
		}
	}
	slices.Reverse(out)
	return out
}

// Apply folds messages 1 to k-1 of body into one digest message. l must be the Layout Scan returned for this body, and k one of its
// Boundaries. It answers false on any doubt, and when the result is not
// smaller than body.
func Apply(body []byte, l Layout, k int, mode Mode) ([]byte, Stats, bool) {
	var st Stats
	if len(body) != l.size || sha256.Sum256(body) != l.sum {
		return nil, st, false
	}
	if !slices.Contains(Boundaries(l, MinKeepTurns), k) {
		return nil, st, false
	}
	text, turns, ok := Digest(body, l, k, mode)
	if !ok {
		return nil, st, false
	}
	msg, ok := digestMessage(text)
	if !ok {
		return nil, st, false
	}
	cutFrom, cutTo := l.Messages[1].Start, l.Messages[k].Start
	out := make([]byte, 0, len(body)-(cutTo-cutFrom)+len(msg)+1)
	out = append(out, body[:cutFrom]...)
	out = append(out, msg...)
	out = append(out, ',')
	out = append(out, body[cutTo:]...)
	if len(out) >= len(body) || !check(body, l, k, out, msg) {
		return nil, st, false
	}
	st = Stats{FoldedTurns: turns, FoldedMessages: k - 1, FoldedBytes: len(body) - len(out), DigestBytes: len(text)}
	return out, st, true
}

// check reads the new body again and compares it with the old one: the
// bytes before message 1 and from message k on are equal, the messages are
// message 0, the digest, then the old messages from k, and no tool result
// lacks its tool_use.
func check(body []byte, l Layout, k int, out, msg []byte) bool {
	cutFrom, cutTo := l.Messages[1].Start, l.Messages[k].Start
	tail := len(body) - cutTo
	if !bytes.Equal(out[:cutFrom], body[:cutFrom]) || !bytes.Equal(out[len(out)-tail:], body[cutTo:]) {
		return false
	}
	nl, ok := Scan(out)
	if !ok || len(nl.Messages) != len(l.Messages)-k+2 {
		return false
	}
	span := func(b []byte, m Message) []byte { return b[m.Start:m.End] }
	if !bytes.Equal(span(out, nl.Messages[0]), span(body, l.Messages[0])) ||
		!bytes.Equal(span(out, nl.Messages[1]), msg) {
		return false
	}
	for i := 2; i < len(nl.Messages); i++ {
		if !bytes.Equal(span(out, nl.Messages[i]), span(body, l.Messages[k+i-2])) {
			return false
		}
	}
	for _, u := range useBefore(nl.Messages) {
		if u < 0 {
			return false
		}
	}
	return true
}
