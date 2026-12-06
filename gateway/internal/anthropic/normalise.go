package anthropic

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"hash"
	"strings"
	"unicode/utf8"

	"gitlab.com/koushamad/aviary/gateway/internal/streamread"
)

// digest is a SHA-256 sum.
type digest [sha256.Size]byte

// block is one content block of a message, read from a request or an answer.
type block struct {
	typ string
	// text is the text of a text block, the thinking of a thinking block, or
	// the flattened content of a tool_result. It is decoded whole.
	text []byte
	// id is the id of a tool_use, or the tool_use_id of a tool_result.
	id    string
	idBad bool
	name  string
	// input is the raw JSON of a tool_use input.
	input   []byte
	isError bool
	// span is the whole block as written.
	span []byte
	// inner is the raw length of the non-text blocks in a tool_result's
	// content, and marks the bytes of the "[type]" marks and joiners that
	// stand for them in text. Only the size counter reads them.
	inner, marks int
}

// msg is one message of a request.
type msg struct {
	role    string
	content []byte // raw JSON of the content value
	digest  digest // of the normalised message
	chain   digest // chain hash up to and including this message
}

func sum(b []byte) digest { return sha256.Sum256(b) }

func validToolID(id string) bool {
	if id == "" || len(id) > 128 {
		return false
	}
	for i := 0; i < len(id); i++ {
		if id[i] < 0x20 || id[i] > 0x7e {
			return false
		}
	}
	return true
}

// msgHasher builds the digest of a normalised message: the role, and per
// block its type and its text, or the tool id, name and input, or the
// tool_use_id and content. Cache marks and thinking blocks are not part of
// it, and an empty text block is not either: a client may drop them.
type msgHasher struct{ h hash.Hash }

func newMsgHasher(role string) *msgHasher {
	m := &msgHasher{h: sha256.New()}
	m.h.Write([]byte(role))
	m.h.Write([]byte{0})
	return m
}

func (m *msgHasher) str(s string) {
	var n [8]byte
	binary.BigEndian.PutUint64(n[:], uint64(len(s)))
	m.h.Write(n[:])
	m.h.Write([]byte(s))
}

func (m *msgHasher) text(s digest) {
	m.h.Write([]byte{'T'})
	m.h.Write(s[:])
}

func (m *msgHasher) tool(id, name string, input digest) {
	m.h.Write([]byte{'U'})
	m.str(id)
	m.str(name)
	m.h.Write(input[:])
}

func (m *msgHasher) result(id string, content digest) {
	m.h.Write([]byte{'R'})
	m.str(id)
	m.h.Write(content[:])
}

func (m *msgHasher) other(typ string, canon digest) {
	m.h.Write([]byte{'O'})
	m.str(typ)
	m.h.Write(canon[:])
}

func (m *msgHasher) sum() (d digest) {
	copy(d[:], m.h.Sum(nil))
	return d
}

// block adds a request block to the digest.
func (m *msgHasher) block(b *block) error {
	switch b.typ {
	case "text":
		if len(b.text) > 0 {
			m.text(sum(b.text))
		}
	case "thinking", "redacted_thinking":
	case "tool_use":
		in, err := inputDigest(b.input)
		if err != nil {
			return err
		}
		m.tool(b.id, b.name, in)
	case "tool_result":
		m.result(b.id, sum(b.text))
	default:
		c, err := canonDigest(b.span, "cache_control")
		if err != nil {
			return err
		}
		m.other(b.typ, c)
	}
	return nil
}

// inputDigest is the canonical digest of a tool input; an empty input is {}.
func inputDigest(in []byte) (digest, error) {
	if len(strings.TrimSpace(string(in))) == 0 {
		in = []byte("{}")
	}
	return canonDigest(in, "")
}

// canonDigest hashes a JSON value without its insignificant white space and
// with its strings decoded, so the form a model streamed and the form a
// client sends back give the same digest. skipKey names a key of the top
// object that is left out.
func canonDigest(span []byte, skipKey string) (digest, error) {
	h := sha256.New()
	l := newLexer(span)
	if err := canonWrite(l, h, skipKey); err != nil {
		return digest{}, err
	}
	if err := l.End(); err != nil {
		return digest{}, err
	}
	var d digest
	copy(d[:], h.Sum(nil))
	return d, nil
}

func canonWrite(l *streamread.Lexer, h hash.Hash, skipKey string) error {
	c, err := l.Peek()
	if err != nil {
		return err
	}
	var n [8]byte
	lenPrefix := func(tag byte, b []byte) {
		binary.BigEndian.PutUint64(n[:], uint64(len(b)))
		h.Write([]byte{tag})
		h.Write(n[:])
		h.Write(b)
	}
	switch {
	case c == '{':
		h.Write([]byte{'{'})
		err := l.Object(func(key string) error {
			if skipKey != "" && key == skipKey {
				return l.Skip()
			}
			lenPrefix('k', []byte(key))
			return canonWrite(l, h, "")
		})
		h.Write([]byte{'}'})
		return err
	case c == '[':
		h.Write([]byte{'['})
		err := l.Array(func(int) error { return canonWrite(l, h, "") })
		h.Write([]byte{']'})
		return err
	case c == '"':
		s, _, err := l.Str(-1)
		lenPrefix('s', s)
		return err
	case c == '-' || (c >= '0' && c <= '9'):
		b, err := l.Number()
		lenPrefix('n', b)
		return err
	}
	lit, err := l.Raw() // Peek already read the space, so Raw starts here
	if err != nil {
		return err
	}
	lenPrefix('l', lit)
	return nil
}

// readBlocks calls fn for each block of a content value: a string is one
// text block, an array holds blocks. depth is the nesting of the value.
func readBlocks(content []byte, depth int, fn func(*block) error) error {
	l := newLexer(content)
	l.Depth = depth
	c, err := l.Peek()
	if err != nil {
		return err
	}
	switch c {
	case '"':
		s, _, err := l.Str(-1)
		if err != nil {
			return err
		}
		if err := l.End(); err != nil {
			return err
		}
		return fn(&block{typ: "text", text: s})
	case '[':
		err := l.Array(func(int) error {
			span, err := l.Raw()
			if err != nil {
				return err
			}
			b, err := readBlock(span, l.Depth)
			if err != nil {
				return err
			}
			return fn(b)
		})
		if err != nil {
			return err
		}
		return l.End()
	}
	return streamread.ErrShape
}

// readBlock reads one block object from its span.
func readBlock(span []byte, depth int) (*block, error) {
	l := newLexer(span)
	l.Depth = depth
	b := &block{span: span}
	var resultContent, fText, fThink []byte
	err := l.Object(func(key string) error {
		switch key {
		case "type":
			s, _, _, err := l.Text(64)
			b.typ = string(s)
			return err
		case "text":
			s, _, ok, err := l.Text(-1)
			if ok {
				fText = s
			}
			return err
		case "thinking":
			s, _, ok, err := l.Text(-1)
			if ok {
				fThink = s
			}
			return err
		case "id", "tool_use_id":
			s, cut, ok, err := l.Text(129)
			if ok {
				b.id = string(s)
				b.idBad = cut || !validToolID(b.id)
			}
			return err
		case "name":
			s, _, _, err := l.Text(200)
			b.name = string(s)
			return err
		case "input":
			raw, err := l.Raw()
			b.input = raw
			return err
		case "content":
			raw, err := l.Raw()
			resultContent = raw
			return err
		case "is_error":
			v, ok, err := l.Boolean()
			b.isError = v && ok
			return err
		}
		return l.Skip()
	})
	if err != nil {
		return nil, err
	}
	if err := l.End(); err != nil {
		return nil, err
	}
	switch b.typ {
	case "text":
		b.text = fText
	case "thinking":
		b.text = fThink
	case "tool_result":
		if resultContent != nil {
			t, inner, marks, err := flatten(resultContent, depth+1)
			if err != nil {
				return nil, err
			}
			b.text, b.inner, b.marks = t, inner, marks
		}
	}
	return b, nil
}

// flatten turns the content of a tool_result into text: a string as it is,
// an array as its text blocks joined by a new line, and any other block as
// its type in brackets. inner is the raw length of those other blocks, and
// marks the length of their brackets and of the joiners, so the size counter
// can count them apart from the text.
func flatten(content []byte, depth int) (out []byte, inner, marks int, err error) {
	err = readBlocks(content, depth, func(b *block) error {
		if len(out) > 0 {
			out = append(out, '\n')
			marks++
		}
		if b.typ == "text" {
			out = append(out, b.text...)
		} else {
			out = append(out, '[')
			out = append(out, b.typ...)
			out = append(out, ']')
			marks += len(b.typ) + 2
			inner += len(b.span)
		}
		return nil
	})
	return out, inner, marks, err
}

// parseMessage reads the role and the content of one message. The role is
// read up to 16 bytes.
func parseMessage(span []byte) (role string, content []byte, err error) {
	l := newLexer(span)
	l.Depth = 1
	err = l.Object(func(key string) error {
		switch key {
		case "role":
			s, _, _, err := l.Text(16)
			role = string(s)
			return err
		case "content":
			content, err = l.Raw()
			return err
		}
		return l.Skip()
	})
	if err == nil {
		err = l.End()
	}
	// Real requests also hold messages with the role "system" (seen on
	// 3 December 2026), so any short role is taken; the caller decides
	// what to show for it.
	if err == nil && (role == "" || content == nil) {
		err = streamread.ErrShape
	}
	return role, content, err
}

// systemText reads the system value: a string, or an array of text blocks
// joined by a new line.
// billingPrefix starts a block of the system prompt that the agent's client
// changes on every call (seen in real traffic on 3 December 2026). It is not
// part of the prompt: with it, every call would look like a new conversation.
const billingPrefix = "x-anthropic-billing-header:"

// maxBillingBlock is the longest block that is taken for the billing line.
const maxBillingBlock = 512

// isBillingBlock tells if a system block is the client's billing line: short,
// one line, with the prefix. A longer block or one with a line break is shown
// as part of the prompt, so the prefix cannot hide instructions from the trace.
func isBillingBlock(text []byte) bool {
	return len(text) <= maxBillingBlock && bytes.HasPrefix(text, []byte(billingPrefix)) &&
		!bytes.ContainsAny(text, "\r\n")
}

func systemText(span []byte) ([]byte, error) {
	if len(span) == 0 || strings.TrimSpace(string(span)) == "null" {
		return nil, nil
	}
	var out []byte
	err := readBlocks(span, 1, func(b *block) error {
		if b.typ != "text" || isBillingBlock(b.text) {
			return nil
		}
		if len(out) > 0 {
			out = append(out, '\n')
		}
		out = append(out, b.text...)
		return nil
	})
	return out, err
}

// threadID is 8 hex characters of the hash of the system prompt and the
// first message.
func threadID(sys digest, first digest) string {
	h := sha256.New()
	h.Write([]byte("aviary-thread\x00"))
	h.Write(sys[:])
	h.Write(first[:])
	return hex.EncodeToString(h.Sum(nil)[:4])
}

func chainNext(prev, m digest) digest {
	h := sha256.New()
	h.Write(prev[:])
	h.Write(m[:])
	var d digest
	copy(d[:], h.Sum(nil))
	return d
}

func chainBase(sys digest) digest {
	h := sha256.New()
	h.Write([]byte("aviary-chain\x00"))
	h.Write(sys[:])
	var d digest
	copy(d[:], h.Sum(nil))
	return d
}

// oneLine turns s into one line of at most max characters: control
// characters, line and paragraph separators and white space become one
// space.
func oneLine(s string, max int) string {
	var b strings.Builder
	n := 0
	space := true // drops leading space
	for _, r := range s {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || r == 0x2028 || r == 0x2029 || r == ' ' || r == 0xa0 || r == 0xfeff {
			if !space {
				b.WriteByte(' ')
				n++
				space = true
			}
		} else {
			b.WriteRune(r)
			n++
			space = false
		}
		if n >= max {
			break
		}
	}
	return strings.TrimRight(b.String(), " ")
}

// cutText returns b as text of at most MaxEventText bytes, and whether it
// was cut.
func cutText(b []byte) (string, bool) {
	if len(b) <= MaxEventText {
		return string(b), false
	}
	b = b[:MaxEventText]
	for len(b) > 0 && !utf8.Valid(b) {
		b = b[:len(b)-1]
	}
	return string(b), true
}
