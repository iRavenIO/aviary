package openai

import (
	"bytes"
	"strconv"
	"strings"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/streamread"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// contextWindows is the window of a model in tokens, by the start of its
// name. The longest start that matches wins; a model of no entry gets no
// contextWindow (plan section 1.6).
//
// Spec is silent: the plan names no model and docs/agents/codex-facts.md
// lists none until a VM check reads Codex's bundled catalog. The one entry is
// the published window of the GPT-5 family; check it with the catalog.
var contextWindows = []struct {
	prefix string
	window int64
}{
	{"gpt-5", 400000},
}

// contextWindow returns the window of a model, or 0 when the table has none.
// A prefix matches the whole name, or a start followed by "-" or ".".
func contextWindow(model string) int64 {
	var best string
	var w int64
	for _, e := range contextWindows {
		if !strings.HasPrefix(model, e.prefix) || len(e.prefix) <= len(best) {
			continue
		}
		if rest := model[len(e.prefix):]; rest != "" && rest[0] != '-' && rest[0] != '.' {
			continue
		}
		best, w = e.prefix, e.window
	}
	return w
}

type usage struct {
	in, cached, out    int64
	hin, hcached, hout bool
}

// response is what the decoder reads of a response object.
type response struct {
	model, status, reason string
	usage                 usage
	output                []byte
	errCode, errMessage   []byte
}

// readResponse reads a response object whose value starts at nesting depth.
func readResponse(span []byte, depth int) (response, error) {
	var r response
	var usageSpan, errSpan, incSpan []byte
	l := newLexer(span)
	l.Depth = depth
	err := l.Object(func(key string) error {
		var err error
		var s []byte
		switch key {
		case "model":
			s, _, _, err = l.Text(200)
			r.model = string(s)
		case "status":
			s, _, _, err = l.Text(64)
			r.status = string(s)
		case "usage":
			usageSpan, err = l.Raw()
		case "output":
			r.output, err = l.Raw()
		case "error":
			errSpan, err = l.Raw()
		case "incomplete_details":
			incSpan, err = l.Raw()
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	if err == nil {
		err = readUsage(usageSpan, depth+1, &r.usage)
	}
	if err == nil && isObject(errSpan) {
		err = readFields(errSpan, depth+1, map[string]*[]byte{"code": &r.errCode, "message": &r.errMessage})
	}
	if err == nil && isObject(incSpan) {
		var reason []byte
		err = readFields(incSpan, depth+1, map[string]*[]byte{"reason": &reason})
		r.reason = string(reason)
	}
	return r, err
}

func isObject(span []byte) bool {
	t := bytes.TrimSpace(span)
	return len(t) > 0 && t[0] == '{'
}

// readFields reads an object and keeps the text of the named fields, cut to
// MaxEventText. Other values are skipped.
func readFields(span []byte, depth int, dst map[string]*[]byte) error {
	l := newLexer(span)
	l.Depth = depth
	err := l.Object(func(key string) error {
		p, ok := dst[key]
		if !ok {
			return l.Skip()
		}
		s, _, _, err := l.Text(MaxEventText)
		*p = s
		return err
	})
	if err == nil {
		err = l.End()
	}
	return err
}

// readUsage reads the usage of a response: input_tokens with
// input_tokens_details.cached_tokens, and output_tokens.
func readUsage(span []byte, depth int, u *usage) error {
	if span == nil || !isObject(span) {
		if span != nil && string(bytes.TrimSpace(span)) != "null" {
			return streamread.ErrShape
		}
		return nil
	}
	l := newLexer(span)
	l.Depth = depth
	err := l.Object(func(key string) error {
		var err error
		var n int64
		var ok bool
		switch key {
		case "input_tokens":
			n, ok, err = l.Count()
			u.in, u.hin = n, ok
		case "output_tokens":
			n, ok, err = l.Count()
			u.out, u.hout = n, ok
		case "input_tokens_details":
			if c, perr := l.Peek(); perr != nil || c != '{' {
				return l.Skip()
			}
			err = l.Object(func(k string) error {
				if k != "cached_tokens" {
					return l.Skip()
				}
				n, ok, err := l.Count()
				u.cached, u.hcached = n, ok
				return err
			})
		default:
			err = l.Skip()
		}
		return err
	})
	if err == nil {
		err = l.End()
	}
	return err
}

// finish sends the context event of the call.
func (c *Call) finish(r response, at time.Time) {
	c.done = true
	if r.model != "" {
		c.model = r.model
	}
	c.stop = r.status
	if r.reason != "" {
		c.stop = r.reason
	}
	c.usage = r.usage
	u := c.usage
	e := ev{kind: wire.EventKindContext, origin: wire.EventOriginResponse, status: wire.EventStatusOK,
		strs: map[string]string{}, ints: map[string]int64{}}
	if w := contextWindow(c.model); w > 0 {
		e.ints["contextWindow"] = w
	}
	if c.model != "" {
		e.strs["model"] = c.model
	}
	if c.stop != "" {
		e.strs["stopReason"] = c.stop
	}
	if ms := at.Sub(c.start).Milliseconds(); ms >= 0 {
		e.ints["durationMs"] = ms
	}
	// OpenAI counts the cached tokens inside input_tokens; the trace keeps
	// them apart, so inputTokens plus cacheReadTokens is the whole input
	// (docs/trace-contract.md, section 5).
	cached := int64(0)
	if u.hcached && (!u.hin || u.cached <= u.in) {
		cached = u.cached
		e.ints["cacheReadTokens"] = cached
	}
	if u.hin {
		e.ints["inputTokens"] = u.in - cached
	}
	if u.hout {
		e.ints["outputTokens"] = u.out
	}
	e.summary = "Model call"
	if c.model != "" {
		e.summary = c.model
	}
	if u.hin && u.hout {
		n := u.in + u.out
		e.ints["contextTokens"] = n
		e.summary += ": " + strconv.FormatInt(n, 10) + " tokens in the window"
	}
	c.send(e, at, false)
	c.off = true
}

// modelError reads the error body of a non-2xx answer: {"error":{"type",
// "code","message"}}. A body of another form gives the note without text.
func (c *Call) modelError(body []byte, at time.Time) {
	var typ, code, msg []byte
	if len(body) > 0 {
		l := newLexer(body)
		err := l.Object(func(key string) error {
			if key != "error" {
				return l.Skip()
			}
			if ch, err := l.Peek(); err != nil || ch != '{' {
				return l.Skip()
			}
			return l.Object(func(k string) error {
				var err error
				switch k {
				case "type":
					typ, _, _, err = l.Text(100)
				case "code":
					code, _, _, err = l.Text(100)
				case "message":
					msg, _, _, err = l.Text(MaxEventText)
				default:
					err = l.Skip()
				}
				return err
			})
		})
		if err != nil || l.End() != nil {
			typ, code, msg = nil, nil, nil
		}
	}
	if len(code) == 0 {
		code = typ
	}
	c.modelErrorText(code, msg, at)
}

// modelErrorText sends the model-error note and ends the call. The message
// is the provider's: any word in it that looks like a key is replaced.
func (c *Call) modelErrorText(code, msg []byte, at time.Time) {
	e := ev{kind: wire.EventKindSystem, origin: wire.EventOriginResponse, status: wire.EventStatusError,
		strs: kv("note", "model-error")}
	e.summary = "Model error"
	if c.status < 200 || c.status > 299 {
		e.ints = map[string]int64{"httpStatus": int64(max(c.status, 0))}
		e.summary += " " + strconv.Itoa(c.status)
	}
	code, msg = scrubKeys(code), scrubKeys(msg)
	switch {
	case len(code) > 0 && len(msg) > 0:
		e.text = []byte(string(code) + ": " + string(msg))
	case len(code)+len(msg) > 0:
		e.text = append(append([]byte(nil), code...), msg...)
	}
	if len(e.text) > 0 {
		e.summary += " " + string(e.text)
	}
	c.send(e, at, false)
	c.done = true
	c.off = true
}

// keyMarks are the starts of credentials an error message may quote: an
// OpenAI key, and an Aviary placeholder.
var keyMarks = []string{"sk-", "sk_", "sess-", "avx_ph_", "bearer"}

// scrubKeys replaces each word of b that holds a key mark with "[redacted]".
// OpenAI quotes a wrong key, partly masked, in its 401 message.
func scrubKeys(b []byte) []byte {
	if len(b) == 0 {
		return b
	}
	words := strings.FieldsFunc(string(b), func(r rune) bool { return r == ' ' || r == '\t' || r == '\n' || r == '\r' })
	changed := false
	for i, w := range words {
		lw := strings.ToLower(w)
		for _, m := range keyMarks {
			if strings.Contains(lw, m) {
				words[i] = "[redacted]"
				changed = true
				break
			}
		}
		// The word after "Bearer" is the token itself.
		if strings.TrimRight(lw, ":") == "bearer" && i+1 < len(words) {
			words[i+1] = "[redacted]"
		}
	}
	if !changed {
		return b
	}
	return []byte(strings.Join(words, " "))
}
