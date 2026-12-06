package anthropic

import (
	"crypto/sha256"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/streamread"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// sseSink lets the shared server-sent events reader use the call's budget
// and notes. The call's lock is held while it is in use.
type sseSink struct {
	c  *Call
	at time.Time
}

func (k sseSink) Off() bool                       { return k.c.off }
func (k sseSink) Hold(dst *[]byte, p []byte) bool { return k.c.appendHeld(dst, p) }
func (k sseSink) Give(n int)                      { k.c.give(n) }
func (k sseSink) Drop(dst *[]byte)                { k.c.drop(dst) }
func (k sseSink) TooLong(reason string)           { k.c.fail(wire.EventOriginResponse, reason, k.at) }
func (k sseSink) OverBudget() {
	k.c.gap(wire.EventOriginResponse, "the decoder holds too much data", k.at)
}
func (k sseSink) Event(data []byte) { k.c.process(data, k.at) }

// sseFeed reads the next bytes of a server-sent answer. A line over
// MaxLineBytes ends the decoding.
func (c *Call) sseFeed(p []byte, at time.Time) {
	c.sse.Feed(p, sseSink{c: c, at: at})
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
	err := l.Object(func(key string) error {
		var err error
		switch key {
		case "type":
			var s []byte
			s, _, _, err = l.Text(64)
			typ = string(s)
		case "index":
			idx, idxOK, err = l.Count()
		case "message":
			message, err = l.Raw()
		case "content_block":
			blk, err = l.Raw()
		case "delta":
			delta, err = l.Raw()
		case "usage":
			usageSpan, err = l.Raw()
		case "error":
			errSpan, err = l.Raw()
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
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
		ml.Depth = 1
		var us []byte
		err := ml.Object(func(key string) error {
			var err error
			switch key {
			case "model":
				var s []byte
				s, _, _, err = ml.Text(200)
				c.model = string(s)
			case "usage":
				us, err = ml.Raw()
			default:
				err = ml.Skip()
			}
			return err
		})
		if err == nil {
			err = ml.End()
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
		dl.Depth = 1
		err := dl.Object(func(key string) error {
			var err error
			switch key {
			case "type":
				var s []byte
				s, _, _, err = dl.Text(64)
				dt = string(s)
			case "text", "thinking":
				var s []byte
				s, _, _, err = dl.Text(-1)
				text = append(text, s...)
			case "partial_json":
				partial, _, _, err = dl.Text(-1)
			default:
				err = dl.Skip()
			}
			return err
		})
		if err == nil {
			err = dl.End()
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
		bs.text = streamread.TrimPartial(bs.text)
		c.emitBlock(bs, s, at)
		c.give(len(bs.text) + len(bs.input))
	case "message_delta":
		if !c.started {
			bad()
			return
		}
		if delta != nil {
			dl := newLexer(delta)
			dl.Depth = 1
			err := dl.Object(func(key string) error {
				if key != "stop_reason" {
					return dl.Skip()
				}
				s, _, _, err := dl.Text(64)
				if len(s) > 0 {
					c.stop = string(s)
				}
				return err
			})
			if err == nil {
				err = dl.End()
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
