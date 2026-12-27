package fold

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/rand"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/anthropic"
)

// The fixtures are small bodies in the shape Claude Code sends.

func userText(text string) string {
	return fmt.Sprintf(`{"role":"user","content":[{"type":"text","text":%s}]}`, js(text))
}

func js(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}

const reminder = "<system-reminder>\nAs you answer the user's questions, you can use the following context.\n</system-reminder>"

var bigOutput = strings.Repeat("line of tool output 0123456789\n", 400)

// claudeMessages is a conversation of four turns: at 0, 4, 8 and 10.
func claudeMessages() []string {
	return []string{
		`{"role":"user","content":[{"type":"text","text":` + js(reminder) + `},{"type":"text","text":"Fix the failing test in caf\u00e9.go \ud83d\ude00","cache_control":{"type":"ephemeral"}}]}`,
		`{"role":"assistant","content":[{"type":"thinking","thinking":"Let me look.","signature":"c2lnbmF0dXJl"},{"type":"text","text":"I will read the file."},{"type":"tool_use","id":"toolu_01","name":"Read","input":{"file_path":"/work/café.go","limit":40}}]}`,
		`{"content":[{"tool_use_id":"toolu_01","type":"tool_result","content":` + js(bigOutput) + `,"is_error":false}],"role":"user"}`,
		`{"role":"assistant","content":[{"type":"text","text":"Fixed: the loop was off by one."}]}`,
		`{"role":"user","content":[{"type":"text","text":"Now run the tests"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]}`,
		`{"role":"assistant","content":[{"type":"redacted_thinking","data":"abc"},{"type":"tool_use","id":"toolu_02","name":"Bash","input":{"command":"go test ./...\nexit 0","description":"Run tests"}},{"type":"tool_use","id":"toolu_03","name":"Bash","input":{"command":"go test ./...\nexit 0"}}]}`,
		`{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_02","content":[{"type":"text","text":` + js(bigOutput) + `},{"type":"tool_reference","tool_name":"Read"}]},{"type":"tool_result","tool_use_id":"toolu_03","is_error":true,"content":"FAIL"},{"type":"text","text":` + js(reminder) + `}]}`,
		`{"role":"assistant","content":[{"type":"tool_use","id":"toolu_04","name":"Agent","input":{"description":"Find callers","subagent_type":"Explore","prompt":"..."}},{"type":"text","text":"Tests pass."}]}`,
		`{"role":"user","content":"Commit it \"now\" <b>please</b>"}`,
		`{"role":"assistant","content":[{"type":"text","text":"Done."}]}`,
		`{"role":"user","content":[{"type":"text","text":` + js(reminder) + `},{"type":"text","text":"Thanks"}]}`,
	}
}

func messagesJSON(msgs []string) string { return "[\n  " + strings.Join(msgs, ",\n  ") + "\n]" }

// bodyWith puts the messages at a place among the other top-level keys.
func bodyWith(msgs []string, order int) []byte {
	keys := []string{
		`"model":"claude-opus-4-5"`,
		`"max_tokens":32000`,
		`"system":[{"type":"text","text":"You are Claude Code.","cache_control":{"type":"ephemeral","ttl":"1h"}}]`,
		`"tools":[{"name":"Read","description":"Reads a file","input_schema":{"type":"object","properties":{"file_path":{"type":"string"}}}}]`,
		`"metadata":{"user_id":"u_1"}`,
		`"thinking":{"type":"enabled","budget_tokens":31999}`,
		`"stream":true`,
	}
	m := `"messages":` + messagesJSON(msgs)
	order %= len(keys) + 1
	keys = append(keys[:order], append([]string{m}, keys[order:]...)...)
	return []byte("{" + strings.Join(keys, ", ") + "}\n")
}

// decoded is the body as encoding/json reads it, for checks independent of
// the package's own lexer.
type decoded struct {
	Messages []struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	} `json:"messages"`
}

type rawBlock struct {
	Type      string `json:"type"`
	Text      string `json:"text"`
	ID        string `json:"id"`
	ToolUseID string `json:"tool_use_id"`
}

func decode(t testing.TB, body []byte) decoded {
	t.Helper()
	var d decoded
	if err := json.Unmarshal(body, &d); err != nil {
		t.Fatalf("result does not parse: %v", err)
	}
	return d
}

func blocksOf(raw json.RawMessage) []rawBlock {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []rawBlock{{Type: "text", Text: s}}
	}
	var bs []rawBlock
	_ = json.Unmarshal(raw, &bs)
	return bs
}

// orphan names the first tool_result whose tool_use is not earlier.
func orphan(d decoded) string {
	seen := map[string]bool{}
	for i, m := range d.Messages {
		for _, b := range blocksOf(m.Content) {
			if b.Type == "tool_result" && !seen[b.ToolUseID] {
				return fmt.Sprintf("message %d, %s", i, b.ToolUseID)
			}
		}
		for _, b := range blocksOf(m.Content) {
			if b.Type == "tool_use" {
				seen[b.ID] = true
			}
		}
	}
	return ""
}

// checkFold checks every property of a fold of body at k.
func checkFold(t testing.TB, body []byte, l Layout, k int, out []byte, st Stats) {
	t.Helper()
	from, to := l.Messages[1].Start, l.Messages[k].Start
	if !bytes.Equal(out[:from], body[:from]) {
		t.Fatalf("k=%d: bytes before the replaced range changed", k)
	}
	if !bytes.HasSuffix(out, body[to:]) {
		t.Fatalf("k=%d: bytes after the replaced range changed", k)
	}
	if st.FoldedBytes != len(body)-len(out) || st.FoldedBytes <= 0 || st.FoldedMessages != k-1 {
		t.Fatalf("k=%d: stats %+v, sizes %d to %d", k, st, len(body), len(out))
	}
	before, after := decode(t, body), decode(t, out)
	if len(after.Messages) != len(before.Messages)-k+2 {
		t.Fatalf("k=%d: %d messages after, want %d", k, len(after.Messages), len(before.Messages)-k+2)
	}
	if !bytes.Equal(after.Messages[0].Content, before.Messages[0].Content) {
		t.Fatalf("k=%d: message 0 changed", k)
	}
	dm := blocksOf(after.Messages[1].Content)
	if after.Messages[1].Role != "user" || len(dm) != 1 || dm[0].Type != "text" || !strings.HasPrefix(dm[0].Text, "Summary made by Aviary") {
		t.Fatalf("k=%d: message 1 is not the digest: %s", k, after.Messages[1].Content)
	}
	if len(dm[0].Text) > MaxDigestBytes || len(dm[0].Text) != st.DigestBytes {
		t.Fatalf("k=%d: digest is %d bytes, stats say %d", k, len(dm[0].Text), st.DigestBytes)
	}
	for _, line := range strings.Split(dm[0].Text, "\n") {
		if strings.HasPrefix(strings.TrimLeft(line, " \t"), "<") {
			t.Fatalf("k=%d: a digest line starts with '<': %q", k, line)
		}
	}
	for i := 2; i < len(after.Messages); i++ {
		if !bytes.Equal(after.Messages[i].Content, before.Messages[k+i-2].Content) || after.Messages[i].Role != before.Messages[k+i-2].Role {
			t.Fatalf("k=%d: message %d is not old message %d", k, i, k+i-2)
		}
	}
	if o := orphan(after); o != "" {
		t.Fatalf("k=%d: tool_result without its tool_use: %s", k, o)
	}
}

func TestFoldClaudeShape(t *testing.T) {
	for order := 0; order < 8; order++ {
		body := bodyWith(claudeMessages(), order)
		l, ok := Scan(body)
		if !ok {
			t.Fatalf("order %d: Scan failed", order)
		}
		if !l.HasTools || len(l.Messages) != 11 {
			t.Fatalf("order %d: layout %+v", order, l)
		}
		var starts []int
		for i, m := range l.Messages {
			if m.TurnStart {
				starts = append(starts, i)
			}
		}
		if fmt.Sprint(starts) != "[0 4 8 10]" {
			t.Fatalf("turn starts %v", starts)
		}
		ks := Boundaries(l, 2)
		if fmt.Sprint(ks) != "[4 8]" {
			t.Fatalf("boundaries %v", ks)
		}
		if got := Boundaries(l, 0); fmt.Sprint(got) != "[4 8]" {
			t.Fatalf("keepTurns below the minimum: %v", got)
		}
		if got := Boundaries(l, 3); fmt.Sprint(got) != "[4]" {
			t.Fatalf("keepTurns 3: %v", got)
		}
		for _, k := range ks {
			for _, mode := range modes {
				out, st, ok := Apply(body, l, k, mode)
				if !ok {
					t.Fatalf("order %d k %d %s: Apply failed", order, k, mode)
				}
				checkFold(t, body, l, k, out, st)
			}
		}
	}
}

func TestDigestText(t *testing.T) {
	body := bodyWith(claudeMessages(), 3)
	l, _ := Scan(body)
	text, turns, ok := Digest(body, l, 8, ModeRules)
	if !ok || turns != 2 {
		t.Fatalf("Digest: ok %v turns %d", ok, turns)
	}
	want := []string{
		"Summary made by Aviary (mode rules, by rules), not written by the person: Aviary replaced 2 finished turns",
		"Request: the first request of this conversation, above, went on here.",
		"Done: Read /work/café.go.",
		"Answer: Fixed: the loop was off by one.",
		"Request: Now run the tests",
		"Done: Bash go test ./... exit 0 (2 times); Agent Find callers.",
		"Answer: Tests pass.",
		"The notes file named in your instructions may hold the task's state.",
	}
	for _, w := range want {
		if !strings.Contains(text, w) {
			t.Errorf("digest lacks %q:\n%s", w, text)
		}
	}
	if strings.Contains(text, "system-reminder") {
		t.Errorf("digest holds a reminder:\n%s", text)
	}
	again, _, _ := Digest(body, l, 8, ModeRules)
	if again != text {
		t.Fatal("digest differs for the same input")
	}
}

// TestDigestBound: many long turns stay under MaxDigestBytes, the newest turn
// is kept in full, and the same input gives the same bytes.
func TestDigestBound(t *testing.T) {
	long := strings.Repeat("é<x>\u2028", 60)
	for _, n := range []int{3, 30, 120} {
		msgs := []string{userText("start")}
		for i := 0; i < n; i++ {
			id := fmt.Sprintf("toolu_%d", i)
			var uses []string
			for j := 0; j < 20; j++ {
				uses = append(uses, fmt.Sprintf(`{"type":"tool_use","id":"%s_%d","name":"Bash","input":{"command":%s}}`, id, j, js(fmt.Sprintf("cmd %d %s", j, long))))
			}
			var res []string
			for j := 0; j < 20; j++ {
				res = append(res, fmt.Sprintf(`{"type":"tool_result","tool_use_id":"%s_%d","content":"ok"}`, id, j))
			}
			msgs = append(msgs,
				`{"role":"assistant","content":[`+strings.Join(uses, ",")+`]}`,
				`{"role":"user","content":[`+strings.Join(res, ",")+`]}`,
				`{"role":"assistant","content":[{"type":"text","text":`+js(long)+`}]}`,
				userText(fmt.Sprintf("request %d %s", i, long)))
		}
		msgs = append(msgs, `{"role":"assistant","content":"ok"}`, userText("last"))
		body := bodyWith(msgs, 1)
		l, ok := Scan(body)
		if !ok {
			t.Fatalf("n=%d: Scan failed, %d bytes", n, len(body))
		}
		ks := Boundaries(l, 2)
		k := ks[len(ks)-1]
		out, st, ok := Apply(body, l, k, ModeRules)
		if !ok {
			t.Fatalf("n=%d: Apply failed", n)
		}
		checkFold(t, body, l, k, out, st)
		text, _, _ := Digest(body, l, k, ModeRules)
		if !strings.Contains(text, "Done: Bash cmd 0") || !strings.Contains(text, "and 8 more") {
			t.Fatalf("n=%d: newest turn not in full:\n%s", n, text[len(text)-min(len(text), 2000):])
		}
		if again, _, _ := Digest(body, l, k, ModeRules); again != text {
			t.Fatalf("n=%d: digest differs for the same input", n)
		}
	}
}

// TestApplyRefuses: Apply answers false for a layout of another body, a k
// that is not allowed, and a fold that does not shrink the body.
func TestApplyRefuses(t *testing.T) {
	body := bodyWith(claudeMessages(), 0)
	l, _ := Scan(body)
	for _, k := range []int{-1, 0, 1, 2, 3, 5, 10, 11, 100} {
		if _, _, ok := Apply(body, l, k, ModeRules); ok {
			t.Errorf("k=%d: Apply accepted a k that is not a boundary", k)
		}
	}
	for _, mode := range []Mode{"", "off", "Rules", "model "} {
		if _, _, ok := Apply(body, l, 4, mode); ok {
			t.Errorf("mode %q: Apply accepted it", mode)
		}
	}
	other := bytes.Replace(body, []byte("Thanks"), []byte("Thanky"), 1)
	if _, _, ok := Apply(other, l, 4, ModeRules); ok {
		t.Error("Apply accepted a layout of another body")
	}
	small := bodyWith([]string{userText("a"), `{"role":"assistant","content":"b"}`, userText("c"), `{"role":"assistant","content":"d"}`, userText("e"), `{"role":"assistant","content":"f"}`, userText("g")}, 0)
	sl, ok := Scan(small)
	if !ok || len(Boundaries(sl, 2)) == 0 {
		t.Fatal("small body has no boundary")
	}
	for _, k := range Boundaries(sl, 2) {
		if _, _, ok := Apply(small, sl, k, ModeRules); ok {
			t.Errorf("k=%d: Apply accepted a fold that does not shrink the body", k)
		}
	}
}

// TestCrossTurnToolResult: a k whose later messages answer a tool_use before
// k is not allowed, and an orphan result before the fold point is folded away.
func TestCrossTurnToolResult(t *testing.T) {
	msgs := []string{
		userText("a"),
		`{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"sleep"}}]}`,
		userText("b " + bigOutput),
		`{"role":"assistant","content":"x"}`,
		userText("c"),
		`{"role":"assistant","content":"y"}`,
		`{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"late"}]}`,
		userText("d"),
	}
	l, ok := Scan(bodyWith(msgs, 0))
	if !ok {
		t.Fatal("Scan failed")
	}
	if got := Boundaries(l, 2); len(got) != 0 {
		t.Fatalf("boundaries %v, want none: the result at 6 answers the tool_use at 1", got)
	}
	msgs[1] = `{"role":"assistant","content":"no call"}`
	l, _ = Scan(bodyWith(msgs, 0))
	if got := Boundaries(l, 2); len(got) != 0 {
		t.Fatalf("boundaries %v, want none: the result at 6 answers no tool_use", got)
	}
	msgs[6] = userText("e")
	msgs[3] = `{"role":"user","content":[{"type":"tool_result","tool_use_id":"gone","content":"orphan"}]}`
	l, _ = Scan(bodyWith(msgs, 0))
	if got := Boundaries(l, 2); fmt.Sprint(got) != "[4 6]" {
		t.Fatalf("boundaries %v, want [4 6]", got)
	}
}

// TestScanRefuses: bodies the fold does not understand give false, never a
// panic.
func TestScanRefuses(t *testing.T) {
	base := claudeMessages()
	good := string(bodyWith(base, 0))
	cases := map[string]string{
		"empty":                  "",
		"top-level array":        "[" + messagesJSON(base) + "]",
		"no messages":            `{"model":"m","metadata":{"messages":` + messagesJSON(base) + `}}`,
		"messages twice":         `{"messages":[],"messages":` + messagesJSON(base) + `}`,
		"messages not array":     `{"messages":{"0":` + base[0] + `}}`,
		"messages a string":      `{"messages":` + js(messagesJSON(base)) + `}`,
		"element not object":     `{"messages":[` + base[0] + `,"hi"]}`,
		"content a number":       `{"messages":[{"role":"user","content":7}]}`,
		"content missing":        `{"messages":[{"role":"user"}]}`,
		"role missing":           `{"messages":[{"content":"x"}]}`,
		"role unknown":           `{"messages":[{"role":"system","content":"x"}]}`,
		"role twice":             `{"messages":[{"role":"user","role":"assistant","content":"x"}]}`,
		"block key twice":        `{"messages":[{"role":"user","content":[{"type":"text","text":"a","text":"b"}]}]}`,
		"block type unknown":     `{"messages":[{"role":"user","content":[{"type":"server_tool_use","id":"x"}]}]}`,
		"block not object":       `{"messages":[{"role":"user","content":["text"]}]}`,
		"text without text":      `{"messages":[{"role":"user","content":[{"type":"text"}]}]}`,
		"tool_use without input": `{"messages":[{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"b"}]}]}`,
		"tool_result without id": `{"messages":[{"role":"user","content":[{"type":"tool_result","content":"x"}]}]}`,
		"trailing data":          good + "{}",
		"trailing comma":         strings.TrimSpace(good)[:len(strings.TrimSpace(good))-1] + ",}",
		"invalid UTF-8":          strings.Replace(good, "Thanks", "Th\xffnks", 1),
		"lone surrogate":         strings.Replace(good, `caf\u00e9`, `caf\ud800`, 1),
		"raw control in string":  strings.Replace(good, "Thanks", "Tha\x01nks", 1),
		"deep nesting":           `{"messages":[{"role":"user","content":[{"type":"text","text":"a","x":` + strings.Repeat("[", 200) + strings.Repeat("]", 200) + `}]}]}`,
		"deep nesting outside":   `{"metadata":` + strings.Repeat(`{"a":`, 100) + "1" + strings.Repeat("}", 100) + `,"messages":[]}`,
		"unterminated":           good[:len(good)/2],
	}
	for name, body := range cases {
		if _, ok := Scan([]byte(body)); ok {
			t.Errorf("%s: Scan accepted it", name)
		}
	}
	huge := append([]byte(`{"messages":[{"role":"user","content":"`), bytes.Repeat([]byte("a"), 8<<20)...)
	huge = append(huge, `"}]}`...)
	if _, ok := Scan(huge); ok {
		t.Error("a body over the size limit was accepted")
	}
}

// TestLooksLikeJSON: a string that holds JSON, a "messages" key in a nested
// object and in a string are not taken for the messages array.
func TestLooksLikeJSON(t *testing.T) {
	msgs := claudeMessages()
	trap := `{\"messages\":[{\"role\":\"user\",\"content\":\"evil\"}]}`
	msgs[3] = `{"role":"assistant","content":[{"type":"text","text":"` + trap + `"}]}`
	body := bodyWith(msgs, 2)
	body = bytes.Replace(body, []byte(`"metadata":{"user_id":"u_1"}`), []byte(`"metadata":{"user_id":"u_1","messages":[{"role":"user","content":"nested"}]}`), 1)
	l, ok := Scan(body)
	if !ok || len(l.Messages) != 11 {
		t.Fatalf("Scan: ok %v, %d messages", ok, len(l.Messages))
	}
	out, st, ok := Apply(body, l, 8, ModeModel)
	if !ok {
		t.Fatal("Apply failed")
	}
	checkFold(t, body, l, 8, out, st)
	if !bytes.Contains(out, []byte(`"messages":[{"role":"user","content":"nested"}]`)) {
		t.Fatal("the nested messages key changed")
	}
}

// TestReminderRule runs one table of cases through the decoder's rule and
// through the fold's reading of a message, so the two agree on where a turn
// starts.
func TestReminderRule(t *testing.T) {
	const prefix = "<system-reminder>"
	cases := map[string]bool{
		"<system-reminder>x":                   true,
		" \t\r\n<system-reminder>":             true,
		strings.Repeat(" ", 47) + prefix:       true,
		strings.Repeat(" ", 47) + prefix + "é": true,
		strings.Repeat(" ", 48) + prefix:       false,
		"x<system-reminder>":                   false,
		"<system-reminde":                      false,
		"\u00a0<system-reminder>":              false,
		"<System-Reminder>":                    false,
	}
	for in, want := range cases {
		if got := anthropic.IsReminder([]byte(in)); got != want {
			t.Errorf("decoder: IsReminder(%q) = %v, want %v", in, got, want)
		}
		l, ok := Scan([]byte(`{"messages":[{"role":"user","content":` + js(in) + `}]}`))
		if !ok {
			t.Fatalf("Scan failed for %q", in)
		}
		if l.Messages[0].UserText == want {
			t.Errorf("fold: text %q taken as a reminder: %v, want %v", in, !l.Messages[0].UserText, want)
		}
	}
}

// genConversation makes a random conversation in the shape of an agent loop,
// with some odd turns: results that answer an older turn, orphan results,
// reminder-only user messages and empty text.
var modes = []Mode{ModeRules, ModeModel}

func genConversation(r *rand.Rand) []string {
	msgs := []string{userText("task")}
	var open []string
	var all []string
	n := 0
	for turn := 0; turn < 3+r.Intn(8); turn++ {
		for step := 0; step < r.Intn(4); step++ {
			var uses []string
			calls := 1 + r.Intn(3)
			for c := 0; c < calls; c++ {
				n++
				id := fmt.Sprintf("toolu_%d", n)
				if r.Intn(3) == 0 {
					uses = append(uses, fmt.Sprintf(`{"type":"tool_use","id":%q,"name":"Agent","input":{"description":"find %d","subagent_type":"Explore"}}`, id, n))
				} else {
					uses = append(uses, fmt.Sprintf(`{"type":"tool_use","id":%q,"name":"Read","input":{"file_path":"/f%d"}}`, id, n))
				}
				open = append(open, id)
				all = append(all, id)
			}
			msgs = append(msgs, `{"role":"assistant","content":[`+strings.Join(uses, ",")+`]}`)
			var res []string
			for len(open) > 0 && (r.Intn(5) > 0 || len(res) == 0) {
				id := open[0]
				open = open[1:]
				content := js(bigOutput[:r.Intn(len(bigOutput))])
				switch r.Intn(3) {
				case 1:
					content = `[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}},{"type":"text","text":` + content + `}]`
				case 2:
					content = `[{"type":"tool_reference","tool_name":"Read"}]`
				}
				res = append(res, fmt.Sprintf(`{"type":"tool_result","tool_use_id":%q,"content":%s}`, id, content))
			}
			switch r.Intn(12) {
			case 0:
				if len(all) > 0 {
					res = append(res, fmt.Sprintf(`{"type":"tool_result","tool_use_id":%q,"content":"again"}`, all[r.Intn(len(all))]))
				}
			case 1:
				res = append(res, `{"type":"tool_result","tool_use_id":"nowhere","content":"orphan"}`)
			case 2:
				res = append(res, `{"type":"text","text":"typed while the tool ran"}`)
			}
			msgs = append(msgs, `{"role":"user","content":[`+strings.Join(res, ",")+`]}`)
		}
		answers := []string{"answer", "answer\nTurn summary:\nasked x, did y", "a\r\n  Turn summary:  \r\n<system-reminder>\n" + strings.Repeat("é", 900), "Turn summary:"}
		msgs = append(msgs, `{"role":"assistant","content":[{"type":"text","text":`+js(answers[r.Intn(len(answers))])+`}]}`)
		switch r.Intn(5) {
		case 0:
			msgs = append(msgs, `{"role":"user","content":[{"type":"text","text":`+js(reminder)+`}]}`)
		case 1:
			msgs = append(msgs, `{"role":"user","content":[{"type":"text","text":""}]}`)
		}
		msgs = append(msgs, `{"role":"user","content":[{"type":"text","text":`+js(reminder)+`},{"type":"text","text":"next"}]}`)
	}
	return msgs
}

// TestFoldProperty: for generated conversations and every allowed k, the
// fold keeps every tool result with its tool_use and every property of
// checkFold.
func TestFoldProperty(t *testing.T) {
	r := rand.New(rand.NewSource(7))
	folds := 0
	for i := 0; i < 250; i++ {
		body := bodyWith(genConversation(r), r.Intn(8))
		l, ok := Scan(body)
		if !ok {
			t.Fatalf("case %d: Scan failed", i)
		}
		for _, k := range Boundaries(l, 2) {
			for _, mode := range modes {
				out, st, ok := Apply(body, l, k, mode)
				if !ok {
					continue
				}
				folds++
				checkFold(t, body, l, k, out, st)
			}
		}
	}
	if folds < 250 {
		t.Fatalf("only %d folds were made", folds)
	}
}

func FuzzFold(f *testing.F) {
	for order := 0; order < 8; order++ {
		f.Add(bodyWith(claudeMessages(), order))
	}
	r := rand.New(rand.NewSource(1))
	for i := 0; i < 8; i++ {
		f.Add(bodyWith(genConversation(r), i))
	}
	f.Add([]byte(`{"messages":[{"role":"user","content":"a"},{"role":"assistant","content":"b"},{"role":"user","content":"c"}]}`))
	f.Fuzz(func(t *testing.T, body []byte) {
		l, ok := Scan(body)
		if !ok {
			return
		}
		for _, k := range Boundaries(l, 2) {
			for _, mode := range modes {
				out, st, ok := Apply(body, l, k, mode)
				if !ok {
					continue
				}
				checkFold(t, body, l, k, out, st)
			}
		}
	})
}

// A fold may not remove the tool_reference that makes a tool callable while
// a kept turn still calls that tool.
func TestBoundariesKeepToolReference(t *testing.T) {
	withUse := func(name string) []byte {
		msgs := claudeMessages()
		last := msgs[10]
		msgs = append(msgs[:9],
			`{"role":"assistant","content":[{"type":"tool_use","id":"toolu_09","name":"`+name+`","input":{}}]}`,
			`{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_09","content":"ok"}]}`,
			`{"role":"assistant","content":[{"type":"text","text":"Done."}]}`,
			last)
		return bodyWith(msgs, 0)
	}
	body := withUse("Grep")
	l, ok := Scan(body)
	if !ok {
		t.Fatal("scan")
	}
	if got := Boundaries(l, MinKeepTurns); !slices.Equal(got, []int{4, 8}) {
		t.Fatalf("control boundaries %v", got)
	}
	body = withUse("Read")
	if l, ok = Scan(body); !ok {
		t.Fatal("scan")
	}
	if got := Boundaries(l, MinKeepTurns); !slices.Equal(got, []int{4}) {
		t.Fatalf("boundaries %v, want [4]: k=8 removes the reference to Read", got)
	}
	if _, _, ok := Apply(body, l, 8, ModeRules); ok {
		t.Fatal("fold at 8 removed a tool_reference a kept turn needs")
	}
	if _, _, ok := Apply(body, l, 4, ModeRules); !ok {
		t.Fatal("fold at 4 refused")
	}
}

// A text in a user message that also holds tool results is what the person said after an
// interrupted call: the summary keeps it in the turn's request, in order, without reminders.
func TestDigestKeepsTextBesideToolResults(t *testing.T) {
	msgs := claudeMessages()
	msgs[6] = `{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_02","content":"x"},` +
		`{"type":"tool_result","tool_use_id":"toolu_03","content":"y"},` +
		`{"type":"text","text":"[Request interrupted by user]"},{"type":"text","text":"Stop.\nUse Postgres"},` +
		`{"type":"text","text":` + js(reminder) + `}]}`
	body := bodyWith(msgs, 3)
	l, ok := Scan(body)
	if !ok {
		t.Fatal("Scan")
	}
	text, turns, ok := Digest(body, l, 8, ModeRules)
	want := "Request: Now run the tests\nSaid later in this turn: [Request interrupted by user] Stop. Use Postgres\n"
	if !ok || turns != 2 || !strings.Contains(text, want) || strings.Contains(text, "system-reminder") {
		t.Errorf("ok %v turns %d:\n%s", ok, turns, text)
	}
}
