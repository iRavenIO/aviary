package anthropic

import (
	"bytes"
	"crypto/sha256"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// sseFeed splits the answer into lines (LF, CR LF or CR) and dispatches an
// event at each empty line, as the server-sent events format says. A line
// over MaxLineBytes ends the decoding.
func (c *Call) sseFeed(p []byte, at time.Time) {
	for len(p) > 0 && !c.off {
		if c.skipLF {
			c.skipLF = false
			if p[0] == '\n' {
				p = p[1:]
				continue
			}
		}
		i := bytes.IndexAny(p, "\r\n")
		if i < 0 {
			c.addLine(p, at)
			return
		}
		c.addLine(p[:i], at)
		if c.off {
			return
		}
		c.endLine(at)
		c.skipLF = p[i] == '\r'
		p = p[i+1:]
	}
}

func (c *Call) addLine(p []byte, at time.Time) {
	if len(c.line)+len(p) > MaxLineBytes {
		c.fail(wire.EventOriginResponse, "a server-sent line is longer than the limit", at)
		c.drop(&c.line)
		return
	}
	if !c.appendHeld(&c.line, p) {
		c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
	}
}

func (c *Call) endLine(at time.Time) {
	line := c.line
	defer func() {
		c.give(len(line))
		c.line = c.line[:0]
	}()
	if len(line) == 0 {
		c.dispatch(at)
		return
	}
	if line[0] == ':' {
		return
	}
	name, val := line, []byte(nil)
	if i := bytes.IndexByte(line, ':'); i >= 0 {
		name, val = line[:i], line[i+1:]
		if len(val) > 0 && val[0] == ' ' {
			val = val[1:]
		}
	}
	if string(name) != "data" {
		return
	}
	if c.hasData {
		if len(c.data)+1+len(val) > MaxLineBytes {
			c.fail(wire.EventOriginResponse, "a server-sent event is longer than the limit", at)
			return
		}
		if !c.appendHeld(&c.data, []byte{'\n'}) {
			c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
			return
		}
	}
	c.hasData = true
	if !c.appendHeld(&c.data, val) {
		c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
	}
}

func (c *Call) dispatch(at time.Time) {
	if !c.hasData {
		return
	}
	data := c.data
	c.hasData = false
	c.data = nil
	c.process(data, at)
	c.give(len(data))
}

// process handles the JSON data of one event. Types it does not know are
// ignored (a ping, a type of a later version); a known type that is not
// shaped as expected ends the decoding with the unrecognized note.
func (c *Call) process(data []byte, at time.Time) {
	if c.done {
		return
	}
	var typ string
	var idx int64
	var idxOK bool
	var message, blk, delta, usageSpan, errSpan []byte
	l := newLexer(data)
	err := l.object(func(key string) error {
		var err error
		switch key {
		case "type":
			var s []byte
			s, _, _, err = l.text(64)
			typ = string(s)
		case "index":
			idx, idxOK, err = l.count()
		case "message":
			message, err = l.raw()
		case "content_block":
			blk, err = l.raw()
		case "delta":
			delta, err = l.raw()
		case "usage":
			usageSpan, err = l.raw()
		case "error":
			errSpan, err = l.raw()
		default:
			err = l.skip()
		}
		return err
	})
	if err == nil {
		err = l.end()
	}
	if err != nil {
		c.fail(wire.EventOriginResponse, "a server-sent event is not valid JSON of the expected form", at)
		return
	}
	bad := func() { c.fail(wire.EventOriginResponse, "a server-sent event is not shaped as expected", at) }
	switch typ {
	case "message_start":
		if c.started || message == nil {
			bad()
			return
		}
		c.started = true
		c.asst, c.asstOK = newMsgHasher("assistant"), true
		ml := newLexer(message)
		ml.depth = 1
		var us []byte
		err := ml.object(func(key string) error {
			var err error
			switch key {
			case "model":
				var s []byte
				s, _, _, err = ml.text(200)
				c.model = string(s)
			case "usage":
				us, err = ml.raw()
			default:
				err = ml.skip()
			}
			return err
		})
		if err == nil {
			err = ml.end()
		}
		if err == nil {
			err = c.readUsage(us)
		}
		if err != nil {
			bad()
		}
	case "content_block_start":
		if !c.started || !idxOK || blk == nil || c.blocks[idx] != nil || len(c.blocks) >= MaxOpenBlocks {
			bad()
			return
		}
		b, err := readBlock(blk, 1)
		if err != nil {
			bad()
			return
		}
		bs := &blockState{typ: b.typ, id: b.id, name: b.name, idBad: b.idBad, sum: sha256.New()}
		c.blocks[idx] = bs
		if b.typ == "text" || b.typ == "thinking" {
			if !c.blockText(bs, b.text) {
				c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
			}
		}
	case "content_block_delta":
		bs := c.blocks[idx]
		if !idxOK || bs == nil || delta == nil {
			bad()
			return
		}
		var dt string
		var text, partial []byte
		dl := newLexer(delta)
		dl.depth = 1
		err := dl.object(func(key string) error {
			var err error
			switch key {
			case "type":
				var s []byte
				s, _, _, err = dl.text(64)
				dt = string(s)
			case "text", "thinking":
				var s []byte
				s, _, _, err = dl.text(-1)
				text = append(text, s...)
			case "partial_json":
				partial, _, _, err = dl.text(-1)
			default:
				err = dl.skip()
			}
			return err
		})
		if err == nil {
			err = dl.end()
		}
		if err != nil {
			bad()
			return
		}
		switch {
		case dt == "text_delta" && bs.typ == "text", dt == "thinking_delta" && bs.typ == "thinking":
			if !c.blockText(bs, text) {
				c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
			}
		case dt == "input_json_delta" && bs.typ == "tool_use":
			switch {
			case bs.over:
			case len(bs.input)+len(partial) > MaxBlockBytes:
				bs.over = true
				c.drop(&bs.input)
			default:
				if !c.appendHeld(&bs.input, partial) {
					c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
				}
			}
		case dt == "text_delta", dt == "thinking_delta", dt == "input_json_delta":
			bad() // a delta that does not fit its block
		}
	case "content_block_stop":
		bs := c.blocks[idx]
		if !idxOK || bs == nil {
			bad()
			return
		}
		delete(c.blocks, idx)
		var s digest
		if bs.sum != nil {
			copy(s[:], bs.sum.Sum(nil))
		}
		bs.text = trimPartial(bs.text)
		c.emitBlock(bs, s, at)
		c.give(len(bs.text) + len(bs.input))
	case "message_delta":
		if !c.started {
			bad()
			return
		}
		if delta != nil {
			dl := newLexer(delta)
			dl.depth = 1
			err := dl.object(func(key string) error {
				if key != "stop_reason" {
					return dl.skip()
				}
				s, _, _, err := dl.text(64)
				if len(s) > 0 {
					c.stop = string(s)
				}
				return err
			})
			if err == nil {
				err = dl.end()
			}
			if err != nil {
				bad()
				return
			}
		}
		if err := c.readUsage(usageSpan); err != nil {
			bad()
		}
	case "message_stop":
		if !c.started {
			bad()
			return
		}
		c.finishMessage(at)
	case "error":
		c.modelError(errBody(errSpan), at)
	}
}

// errBody wraps the error object of an error event as the body of a non-2xx
// answer, which modelError reads.
func errBody(span []byte) []byte {
	if span == nil {
		return nil
	}
	return append(append([]byte(`{"error":`), span...), '}')
}

// blockText adds text to a block: all of it to the digest, the first
// MaxEventText bytes to the event. It reports false when the budget is out.
func (c *Call) blockText(bs *blockState, t []byte) bool {
	bs.sum.Write(t)
	bs.total += len(t)
	if room := MaxEventText - len(bs.text); room > 0 {
		if len(t) > room {
			t = t[:room]
		}
		return c.appendHeld(&bs.text, t)
	}
	return true
}
