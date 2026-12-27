package fold

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/gateway/internal/streamread"
)

// Bounds of the digest.
const (
	// MaxDigestBytes is the most bytes of digest text.
	MaxDigestBytes = 16 << 10
	// requestBytes is the most of a turn's request that is kept.
	requestBytes = 400
	// answerBytes is the most of a turn's answer that is kept.
	answerBytes = 600
	// maxEntries is the most tool entries listed per turn.
	maxEntries = 12
	// argBytes is the most of a tool's short argument that is kept.
	argBytes = 80
	// nameBytes is the most of a tool's name that is kept.
	nameBytes = 64
	// sectionBytes is the most of a turn summary the agent wrote that is
	// kept (mode model).
	sectionBytes = 1500
	// reportBytes is the most of a subagent's report that is kept (mode
	// model).
	reportBytes = 300
)

// Mode is how the digest is made.
type Mode string

const (
	// ModeRules makes the digest by rules only.
	ModeRules Mode = "rules"
	// ModeModel uses the turn summaries the agent wrote and the reports of
	// its subagents, and the rules where they are missing.
	ModeModel Mode = "model"
)

// SectionLine is the line that starts a turn summary the agent wrote.
const SectionLine = "Turn summary:"

// agentTool is the tool whose result is a subagent's report.
const agentTool = "Agent"

// argKeys names, per tool, the input field shown beside it in the digest.
// Nothing else settles the tools beyond Read, Bash and Agent: these are the
// fields Claude Code's own tools take.
var argKeys = map[string]string{
	"Read":         "file_path",
	"Write":        "file_path",
	"Edit":         "file_path",
	"MultiEdit":    "file_path",
	"NotebookEdit": "notebook_path",
	"Bash":         "command",
	"Agent":        "description",
	"Task":         "description",
	"Grep":         "pattern",
	"Glob":         "pattern",
	"WebFetch":     "url",
	"WebSearch":    "query",
	"Skill":        "skill",
}

// clean makes one line of plain text: every control character and line or
// paragraph separator becomes a space, runs of space become one, and the
// result is cut to at most n bytes on a character boundary. The digest's own
// labels start each line, so no line of the digest starts with text from the
// request.
func clean(b []byte, n int) string {
	var sb strings.Builder
	space := false
	for len(b) > 0 && sb.Len() <= n+utf8.UTFMax {
		r, size := utf8.DecodeRune(b)
		b = b[size:]
		if r == utf8.RuneError && size <= 1 {
			r = unicode.ReplacementChar
		}
		if unicode.IsSpace(r) || unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			space = true
			continue
		}
		if space && sb.Len() > 0 {
			sb.WriteByte(' ')
		}
		space = false
		sb.WriteRune(r)
	}
	return cut(sb.String(), n)
}

// cut returns s cut to at most n bytes on a character boundary, with "..."
// added when it was cut (the dots count in n).
func cut(s string, n int) string {
	if len(s) <= n {
		return s
	}
	end := max(n-3, 0)
	for end > 0 && !utf8.RuneStart(s[end]) {
		end--
	}
	return s[:end] + "..."
}

// turn is one finished turn as the digest shows it.
type turn struct {
	request string // empty: the turn goes on from the first request
	later   string // texts of the user's messages that also hold tool results
	entries []string
	answer  string
}

// Digest builds the text that replaces messages 1 to k-1 and the
// number of turns it holds. It reads only those messages of body. l and k
// are as for Apply.
func Digest(body []byte, l Layout, k int, mode Mode) (string, int, bool) {
	if len(body) != l.size || k < 2 || k > len(l.Messages) || (mode != ModeRules && mode != ModeModel) {
		return "", 0, false
	}
	for i := 1; i < k; i++ {
		if m := l.Messages[i]; m.Start < 0 || m.End > len(body) || m.Start >= m.End {
			return "", 0, false
		}
	}
	var turns []*turn
	for i := 1; i < k; i++ {
		m := l.Messages[i]
		if i == 1 || m.TurnStart {
			turns = append(turns, &turn{})
		}
		t := turns[len(turns)-1]
		var next []byte
		if mode == ModeModel && i+1 < k && l.Messages[i+1].Role == "user" {
			next = body[l.Messages[i+1].Start:l.Messages[i+1].End]
		}
		if !readTurnMessage(body[m.Start:m.End], m, t, mode, next) {
			return "", 0, false
		}
	}
	text := render(turns, mode)
	if len(text) > MaxDigestBytes {
		return "", 0, false
	}
	return text, len(turns), true
}

// readTurnMessage adds what one message holds to its turn.
// In mode model, next is the message after an assistant message, where the
// results of its tool calls are, or nil.
func readTurnMessage(span []byte, m Message, t *turn, mode Mode, next []byte) bool {
	// The depth is that of an element of the top-level messages array.
	f, ok := fields(span, 2, "content")
	if !ok || f.get("content") == nil {
		return false
	}
	limit := answerBytes + 4
	if mode == ModeModel && m.Role == "assistant" {
		limit = -1 // the turn summary may be anywhere in the block
	}
	var reports map[string]string
	if mode == ModeModel && m.Role == "assistant" && next != nil {
		reports = agentReports(next)
	}
	var texts [][]byte
	var lastText []byte
	ok = eachBlock(f.get("content"), 3, limit, func(b block) {
		switch b.typ {
		case "text":
			if len(b.text) == 0 {
				return
			}
			if m.Role == "assistant" {
				lastText = b.text
			} else if !isReminder(b.text) {
				texts = append(texts, b.text)
			}
		case "tool_use":
			if m.Role == "assistant" {
				e := entry(b)
				if r, ok := reports[b.id]; ok && b.name == agentTool {
					e += ", report: " + r
				}
				t.entries = append(t.entries, e)
			}
		}
	})
	if !ok {
		return false
	}
	if m.TurnStart {
		t.request = clean(bytes.Join(texts, []byte(" ")), requestBytes)
	} else if said := clean(bytes.Join(texts, []byte(" ")), requestBytes); said != "" {
		// A request typed after an interrupted or refused tool call is joined to its result.
		if t.later != "" {
			said = cut(t.later+" "+said, requestBytes)
		}
		t.later = said
	}
	if m.Role == "assistant" {
		// The answer is the last text block of the turn's last assistant
		// message: a later assistant message replaces it, even without text.
		t.answer = ""
		if mode == ModeModel {
			if sec, ok := section(lastText); ok {
				t.answer = clean(sec, sectionBytes)
			}
		}
		if t.answer == "" {
			t.answer = clean(lastText, answerBytes)
		}
	}
	return true
}

// section returns the text after the last line of text that is exactly
// SectionLine, once spaces and a trailing carriage return are trimmed.
func section(text []byte) ([]byte, bool) {
	found := -1
	for start := 0; start <= len(text); {
		end := bytes.IndexByte(text[start:], '\n')
		if end < 0 {
			end = len(text)
		} else {
			end += start
		}
		line := bytes.TrimSuffix(text[start:end], []byte("\r"))
		if string(bytes.Trim(line, " ")) == SectionLine {
			found = end + 1
		}
		start = end + 1
	}
	if found < 0 {
		return nil, false
	}
	return text[min(found, len(text)):], true
}

// agentReports reads the tool results of a user message: for each
// tool_use_id the text of its result, cut to reportBytes. A result with no
// text is left out.
func agentReports(span []byte) map[string]string {
	f, ok := fields(span, 2, "content")
	if !ok || f.get("content") == nil {
		return nil
	}
	out := map[string]string{}
	eachBlock(f.get("content"), 3, 0, func(b block) {
		if b.typ != "tool_result" || b.content == nil {
			return
		}
		if r := clean(resultText(b.content, b.contentDepth), reportBytes); r != "" {
			out[b.id] = r
		}
	})
	return out
}

// resultText is the text of a tool result's content: a string, or the text
// blocks of an array joined by spaces. Other blocks are skipped. At most a
// little over reportBytes is read.
func resultText(raw []byte, depth int) []byte {
	const room = reportBytes + 8
	if raw[0] == '"' {
		s, _ := str(raw, room)
		return s
	}
	if raw[0] != '[' {
		return nil
	}
	var out []byte
	lx := streamread.NewLexer(raw, limits)
	lx.Depth = depth
	err := lx.Array(func(int) error {
		d := lx.Depth
		span, err := lx.Raw()
		if err != nil || span[0] != '{' || len(out) >= room {
			return err
		}
		f, ok := fields(span, d, "type", "text")
		if !ok || f.get("type") == nil || f.get("text") == nil {
			return nil
		}
		if typ, ok := str(f.get("type"), 16); !ok || string(typ) != "text" {
			return nil
		}
		if s, ok := str(f.get("text"), room-len(out)); ok && len(s) > 0 {
			if len(out) > 0 {
				out = append(out, ' ')
			}
			out = append(out, s...)
		}
		return nil
	})
	if err != nil {
		return nil
	}
	return out
}

// entry is one tool call as the digest shows it: the name and a short
// argument.
func entry(b block) string {
	name := clean([]byte(b.name), nameBytes)
	key, ok := argKeys[b.name]
	if !ok {
		return name
	}
	f, ok := fields(b.input, 5, key)
	if !ok || f.get(key) == nil {
		return name
	}
	v, ok := str(f.get(key), argBytes+4)
	if !ok {
		return name
	}
	arg := clean(v, argBytes)
	if arg == "" {
		return name
	}
	return name + " " + arg
}

// doneLine lists a turn's tool calls, equal neighbours counted, at most
// maxEntries of them.
func doneLine(entries []string) string {
	if len(entries) == 0 {
		return "Done: no tool calls."
	}
	type run struct {
		e string
		n int
	}
	var runs []run
	for _, e := range entries {
		if len(runs) > 0 && runs[len(runs)-1].e == e {
			runs[len(runs)-1].n++
			continue
		}
		runs = append(runs, run{e, 1})
	}
	var parts []string
	for i, r := range runs {
		if i == maxEntries {
			parts = append(parts, fmt.Sprintf("and %d more", len(runs)-maxEntries))
			break
		}
		if r.n > 1 {
			parts = append(parts, fmt.Sprintf("%s (%d times)", r.e, r.n))
		} else {
			parts = append(parts, r.e)
		}
	}
	return "Done: " + strings.Join(parts, "; ") + "."
}

func header(n int, mode Mode) string {
	how := "by rules"
	if mode == ModeModel {
		how = "from the agent's own turn summaries and subagent reports, by rules where they are missing"
	}
	return fmt.Sprintf("Summary made by Aviary (mode %s, %s), not written by the person: Aviary replaced %d finished "+
		"turns of this conversation with this summary. The notes file named in your instructions may hold the task's state.\n",
		mode, how, n)
}

func requestLine(i int, t *turn) string {
	request := t.request
	if request == "" {
		request = "the first request of this conversation, above, went on here."
	}
	if t.later != "" {
		request += "\nSaid later in this turn: " + t.later
	}
	return fmt.Sprintf("\nTurn %d\nRequest: %s\n", i, request)
}

func fullTurn(i int, t *turn) string {
	answer := t.answer
	if answer == "" {
		answer = "no text."
	}
	return requestLine(i, t) + doneLine(t.entries) + "\nAnswer: " + answer + "\n"
}

// render writes the digest. When it is over MaxDigestBytes, the oldest turns
// keep only their request line; when that is not enough, the oldest turns
// are left out and counted. The newest turn is always kept in full: it is
// at most about 8 KiB in mode model, so the digest stays under the bound;
// Digest checks it.
func render(turns []*turn, mode Mode) string {
	parts := make([]string, len(turns))
	total := len(header(len(turns), mode))
	for i, t := range turns {
		parts[i] = fullTurn(i+1, t)
		total += len(parts[i])
	}
	for i := 0; i < len(turns)-1 && total > MaxDigestBytes; i++ {
		short := requestLine(i+1, turns[i])
		total += len(short) - len(parts[i])
		parts[i] = short
	}
	omitted := 0
	omitLine := func(n int) string {
		return fmt.Sprintf("\nTurns 1 to %d are not listed: the summary is full.\n", n)
	}
	for omitted < len(turns)-1 && total > MaxDigestBytes {
		if omitted > 0 {
			total -= len(omitLine(omitted))
		}
		total -= len(parts[omitted])
		omitted++
		total += len(omitLine(omitted))
	}
	var sb strings.Builder
	sb.WriteString(header(len(turns), mode))
	if omitted > 0 {
		sb.WriteString(omitLine(omitted))
	}
	for _, p := range parts[omitted:] {
		sb.WriteString(p)
	}
	return strings.TrimRight(sb.String(), "\n")
}

// digestMessage encodes the digest as one user message with one text block.
func digestMessage(text string) ([]byte, bool) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(text); err != nil {
		return nil, false
	}
	s := bytes.TrimRight(buf.Bytes(), "\n")
	out := make([]byte, 0, len(s)+64)
	out = append(out, `{"role":"user","content":[{"type":"text","text":`...)
	out = append(out, s...)
	out = append(out, `}]}`...)
	return out, true
}
