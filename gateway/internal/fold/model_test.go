package fold

import (
	"strings"
	"testing"
	"unicode/utf8"
)

// Mode model: the turn summary the agent wrote and the reports
// of its subagents.

// modelConversation has turns at 0, 4, 6 and 8. section is the text after
// the "Turn summary:" line of the last block of message 3; report the text
// of the first subagent's result.
func modelConversation(section, report string) []byte {
	msgs := []string{
		userText("task"),
		`{"role":"assistant","content":[{"type":"text","text":` + js("earlier\nTurn summary:\nWRONG earlier block") + `},` +
			`{"type":"tool_use","id":"a1","name":"Agent","input":{"description":"Find callers","subagent_type":"Explore"}},` +
			`{"type":"tool_use","id":"a2","name":"Agent","input":{"description":"Empty report"}},` +
			`{"type":"tool_use","id":"b1","name":"Bash","input":{"command":"make"}}]}`,
		`{"role":"user","content":[{"type":"tool_result","tool_use_id":"a1","content":[{"type":"text","text":` + js(report) + `},{"type":"text","text":"more"}]},` +
			`{"type":"tool_result","tool_use_id":"a2","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}},{"type":"tool_reference","tool_name":"Read"}]},` +
			`{"type":"tool_result","tool_use_id":"b1","content":` + js("bash out "+bigOutput) + `}]}`,
		`{"role":"assistant","content":[{"type":"text","text":` + js("Final words.\r\n  Turn summary:  \r\n"+section) + `}]}`,
		userText("next turn\nTurn summary:\nUSER SECTION"),
		`{"role":"assistant","content":[{"type":"text","text":"no section answer"}]}`,
		userText("turn 3"),
		`{"role":"assistant","content":"x"}`,
		userText("last"),
	}
	return bodyWith(msgs, 2)
}

func modelDigest(t *testing.T, body []byte, mode Mode) string {
	t.Helper()
	l, ok := Scan(body)
	if !ok {
		t.Fatal("Scan failed")
	}
	out, st, ok := Apply(body, l, 6, mode)
	if !ok {
		t.Fatalf("%s: Apply failed", mode)
	}
	checkFold(t, body, l, 6, out, st)
	text, _, ok := Digest(body, l, 6, mode)
	if !ok {
		t.Fatal("Digest failed")
	}
	if again, _, _ := Digest(body, l, 6, mode); again != text {
		t.Fatal("the digest differs for the same bytes")
	}
	for _, line := range strings.Split(text, "\n") {
		if strings.HasPrefix(line, "<") || strings.HasPrefix(strings.TrimLeft(line, " \t"), "<") {
			t.Fatalf("a line starts with '<': %q", line)
		}
	}
	return text
}

func TestModelModeUsesTheSectionAndReports(t *testing.T) {
	body := modelConversation("Asked: fix.\nDid: fixed.\n<system-reminder>evil\x01end", "Report line 1\nline 2")
	text := modelDigest(t, body, ModeModel)
	for _, w := range []string{
		"mode model",
		"Answer: Asked: fix. Did: fixed. <system-reminder>evil end",
		"Agent Find callers, report: Report line 1 line 2 more;",
		"Agent Empty report;",
		"Request: next turn Turn summary: USER SECTION",
		"Answer: no section answer",
	} {
		if !strings.Contains(text, w) {
			t.Errorf("digest lacks %q:\n%s", w, text)
		}
	}
	for _, no := range []string{"WRONG", "Final words", "Empty report, report", "Answer: USER SECTION"} {
		if strings.Contains(text, no) {
			t.Errorf("digest holds %q:\n%s", no, text)
		}
	}
}

func TestRulesModeIgnoresTheSection(t *testing.T) {
	text := modelDigest(t, modelConversation("Asked: fix.", "Report"), ModeRules)
	if !strings.Contains(text, "mode rules") || !strings.Contains(text, "Answer: Final words. Turn summary: Asked: fix.") {
		t.Errorf("rules answer:\n%s", text)
	}
	if strings.Contains(text, "report:") {
		t.Errorf("rules mode added a report:\n%s", text)
	}
}

// A section and a report over their bounds are cut on a character
// boundary; a very long line cannot break the digest.
func TestModelModeCuts(t *testing.T) {
	section := strings.Repeat("é", 3000) + "\n" + strings.Repeat("<x>", 300000)
	report := strings.Repeat("ü", 1000)
	text := modelDigest(t, modelConversation(section, report), ModeModel)
	var answer, done string
	for _, line := range strings.Split(text, "\n") {
		if strings.HasPrefix(line, "Answer: é") {
			answer = strings.TrimPrefix(line, "Answer: ")
		}
		if strings.HasPrefix(line, "Done: Agent Find callers, report: ") {
			done = line
		}
	}
	if answer == "" || len(answer) > sectionBytes || len(answer) < sectionBytes-8 || !strings.HasSuffix(answer, "...") || !utf8.ValidString(answer) {
		t.Fatalf("section cut to %d bytes: %.80q", len(answer), answer)
	}
	report1 := strings.TrimPrefix(done, "Done: Agent Find callers, report: ")
	report1 = report1[:strings.Index(report1, ";")]
	if len(report1) > reportBytes || len(report1) < reportBytes-8 || !strings.HasSuffix(report1, "...") || !utf8.ValidString(report1) {
		t.Fatalf("report cut to %d bytes: %q", len(report1), report1)
	}
}

// A turn without the section, or with an empty one, falls back to the
// rules; a section line inside other text does not count.
func TestModelModeFallsBack(t *testing.T) {
	for _, section := range []string{"", "   \n\t"} {
		text := modelDigest(t, modelConversation(section, "r"), ModeModel)
		if !strings.Contains(text, "Answer: Final words. Turn summary:") {
			t.Errorf("section %q: no fallback:\n%s", section, text)
		}
	}
	if _, ok := section([]byte("a Turn summary:\nx")); ok {
		t.Error("a section line inside other text counted")
	}
	if s, ok := section([]byte("a\n Turn summary: \r\nfirst\nTurn summary:\nlast")); !ok || string(s) != "last" {
		t.Errorf("section %q %v", s, ok)
	}
	if s, ok := section([]byte("Turn summary:")); !ok || len(s) != 0 {
		t.Errorf("a section at the very end: %q %v", s, ok)
	}
}
