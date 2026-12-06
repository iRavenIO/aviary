package openai

import (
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

// partKey names one text part of an answer while it streams: the output
// item, the part in it, and whether it is text, a refusal or a reasoning
// summary.
type partKey struct {
	output, index int64
	kind          byte
}

// part is the text of a streaming part: at most MaxEventText bytes are held.
type part struct {
	text []byte
	cut  bool
}

const (
	kindText     = 't'
	kindRefusal  = 'r'
	kindThinking = 's'
)

// ignored are the event types the decoder knows and has nothing to take
// from: the text and the tool calls come from the events named in process.
var ignored = map[string]bool{
	"response.in_progress":                   true,
	"response.queued":                        true,
	"response.output_item.added":             true,
	"response.content_part.added":            true,
	"response.content_part.done":             true,
	"response.output_text.annotation.added":  true,
	"response.reasoning_summary_part.added":  true,
	"response.reasoning_summary_part.done":   true,
	"response.function_call_arguments.delta": true,
	"response.function_call_arguments.done":  true,
	"response.custom_tool_call_input.delta":  true,
	"response.custom_tool_call_input.done":   true,
}

// sseEvent is the top level of the data of one event.
type sseEvent struct {
	typ                    string
	output, content, summ  int64
	hasOut, hasCont, hasSm bool
	delta, text            []byte
	deltaCut, textCut      bool
	hasText                bool
	item, response         []byte
	code, message          []byte
}

func readEvent(data []byte) (sseEvent, error) {
	var e sseEvent
	l := newLexer(data)
	err := l.Object(func(key string) error {
		var err error
		switch key {
		case "type":
			var s []byte
			var ok bool
			s, _, ok, err = l.Text(64)
			if err == nil && !ok {
				err = streamread.ErrShape
			}
			e.typ = string(s)
		case "output_index":
			e.output, e.hasOut, err = l.Count()
		case "content_index":
			e.content, e.hasCont, err = l.Count()
		case "summary_index":
			e.summ, e.hasSm, err = l.Count()
		case "delta":
			e.delta, e.deltaCut, _, err = l.Text(MaxEventText)
		case "text", "refusal":
			var ok bool
			e.text, e.textCut, ok, err = l.Text(MaxEventText)
			e.hasText = e.hasText || ok
		case "item":
			e.item, err = l.Raw()
		case "response":
			e.response, err = l.Raw()
		case "code":
			e.code, _, _, err = l.Text(100)
		case "message":
			e.message, _, _, err = l.Text(MaxEventText)
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	return e, err
}

// process handles the JSON data of one event. A type the decoder does not
// know gives the unrecognized note once and is skipped; a known type that is
// not shaped as expected ends the decoding with the unrecognized note.
func (c *Call) process(data []byte, at time.Time) {
	if c.done {
		return
	}
	if c.sseEvents++; c.sseEvents > MaxStreamEvents {
		c.fail(wire.EventOriginResponse, "too many server-sent events in one answer", at)
		return
	}
	e, err := readEvent(data)
	if err != nil {
		c.fail(wire.EventOriginResponse, "a server-sent event is not valid JSON of the expected form", at)
		return
	}
	bad := func() { c.fail(wire.EventOriginResponse, "a server-sent event is not shaped as expected", at) }
	switch e.typ {
	case "response.created":
		if e.response != nil {
			r, err := readResponse(e.response, 1)
			if err != nil {
				bad()
				return
			}
			c.model = r.model
		}
	case "response.output_text.delta":
		c.delta(partKey{e.output, e.content, kindText}, e.hasOut && e.hasCont, e, at)
	case "response.refusal.delta":
		c.delta(partKey{e.output, e.content, kindRefusal}, e.hasOut && e.hasCont, e, at)
	case "response.reasoning_summary_text.delta":
		c.delta(partKey{e.output, e.summ, kindThinking}, e.hasOut && e.hasSm, e, at)
	case "response.output_text.done":
		c.partDone(partKey{e.output, e.content, kindText}, e.hasOut && e.hasCont, e, at)
	case "response.refusal.done":
		c.partDone(partKey{e.output, e.content, kindRefusal}, e.hasOut && e.hasCont, e, at)
	case "response.reasoning_summary_text.done":
		c.partDone(partKey{e.output, e.summ, kindThinking}, e.hasOut && e.hasSm, e, at)
	case "response.output_item.done":
		if e.item == nil {
			bad()
			return
		}
		it, err := readItem(e.item, 1)
		if err != nil {
			bad()
			return
		}
		switch {
		case !it.known:
			c.unknown(wire.EventOriginResponse, "an output item of a type the decoder does not know", at)
		case it.typ == itemFunctionCall, it.typ == itemCustomCall, it.typ == itemLocalShellCall:
			c.toolCall(wire.EventOriginResponse, it.callID, it.name, it.args, at)
		case it.typ == itemMessage, it.typ == itemReasoning:
			// Written from their text events.
		default:
			c.unknown(wire.EventOriginResponse, "an output item of a type an answer does not hold", at)
		}
	case "response.completed", "response.incomplete":
		r, err := readResponse(e.response, 1)
		if err != nil || e.response == nil {
			bad()
			return
		}
		c.finish(r, at)
	case "response.failed":
		r, err := readResponse(e.response, 1)
		if err != nil {
			bad()
			return
		}
		c.modelErrorText(r.errCode, r.errMessage, at)
	case "error":
		c.modelErrorText(e.code, e.message, at)
	default:
		if !ignored[e.typ] {
			c.unknown(wire.EventOriginResponse, "a server-sent event of a type the decoder does not know", at)
		}
	}
}

// delta adds the text of a delta event to its part.
func (c *Call) delta(k partKey, ok bool, e sseEvent, at time.Time) {
	if !ok {
		c.fail(wire.EventOriginResponse, "a server-sent event is not shaped as expected", at)
		return
	}
	p := c.parts[k]
	if p == nil {
		if len(c.parts) >= MaxOpenParts {
			c.fail(wire.EventOriginResponse, "too many open parts in one answer", at)
			return
		}
		p = &part{}
		c.parts[k] = p
	}
	t := e.delta
	if room := MaxEventText - len(p.text); len(t) > room {
		t = t[:max(room, 0)]
		p.cut = true
	}
	if e.deltaCut {
		p.cut = true
	}
	if !c.appendHeld(&p.text, t) {
		c.gap(wire.EventOriginResponse, "the decoder holds too much data", at)
	}
}

// partDone writes the event of a finished part. The text of the done event
// is the whole part; without it the deltas are.
func (c *Call) partDone(k partKey, ok bool, e sseEvent, at time.Time) {
	if !ok {
		c.fail(wire.EventOriginResponse, "a server-sent event is not shaped as expected", at)
		return
	}
	var text []byte
	var cut bool
	if p := c.parts[k]; p != nil {
		text, cut = streamread.TrimPartial(p.text), p.cut
		delete(c.parts, k)
		defer c.give(len(p.text))
	}
	if e.hasText {
		text, cut = e.text, e.textCut
	}
	if len(text) == 0 {
		return
	}
	kind := "text"
	if k.kind == kindThinking {
		kind = "thinking"
	}
	strs := kv("part", kind)
	if c.model != "" {
		strs["model"] = c.model
	}
	c.send(ev{kind: wire.EventKindAssistant, origin: wire.EventOriginResponse, status: wire.EventStatusOK,
		summary: string(text), text: text, textCut: cut, strs: strs}, at, false)
}

// decodeJSONAnswer reads an answer that is not streamed: one response
// object with its output items.
func (c *Call) decodeJSONAnswer(at time.Time) {
	r, err := readResponse(c.body, 0)
	if err != nil || r.output == nil {
		c.fail(wire.EventOriginResponse, "the answer is not a model response", at)
		return
	}
	if r.model != "" {
		c.model = r.model
	}
	if r.status == "failed" {
		c.modelErrorText(r.errCode, r.errMessage, at)
		return
	}
	l := newLexer(r.output)
	l.Depth = 1
	err = l.Array(func(int) error {
		raw, err := l.Raw()
		if err != nil {
			return err
		}
		it, err := readItem(raw, 2)
		if err != nil {
			return err
		}
		if c.off {
			return nil
		}
		switch {
		case !it.known:
			c.unknown(wire.EventOriginResponse, "an output item of a type the decoder does not know", at)
		case it.typ == itemMessage:
			c.assistantParts(wire.EventOriginResponse, it.parts, "text", at)
		case it.typ == itemReasoning:
			c.assistantParts(wire.EventOriginResponse, it.parts, "thinking", at)
		case it.typ == itemFunctionCall, it.typ == itemCustomCall, it.typ == itemLocalShellCall:
			c.toolCall(wire.EventOriginResponse, it.callID, it.name, it.args, at)
		default:
			c.unknown(wire.EventOriginResponse, "an output item of a type an answer does not hold", at)
		}
		return nil
	})
	if err == nil {
		err = l.End()
	}
	if err != nil {
		c.fail(wire.EventOriginResponse, "the output of the answer is not what is expected", at)
		return
	}
	if !c.off {
		c.finish(r, at)
	}
}
