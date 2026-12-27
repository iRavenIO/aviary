package browser

import (
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"
)

// scriptMethods run the agent's script in a page. Every one is a step of
// the trace, with or without userGesture: a script can
// send a form or navigate as well as a click can.
var scriptMethods = map[string]bool{
	"Runtime.evaluate":       true,
	"Runtime.callFunctionOn": true,
	"Runtime.compileScript":  true,
	"Runtime.runScript":      true,
}

// ScriptDetailChars is how much of a script its step shows. The detail of a browserEvent is cut at proto.BrowserDetailBytes, so
// fewer may reach the trace.
const ScriptDetailChars = 200

// placeholder matches a cookie placeholder, also cut short, so no
// part of one reaches the trace.
var placeholder = regexp.MustCompile(`avs_[A-Za-z0-9]*`)

// scriptDetail is the detail of a script step: the script's length in
// characters and its start, placeholders masked, on one line. Keys are read
// exactly, as Chromium reads them. Runtime.runScript names a compiled
// script by id; its text was in the step of its Runtime.compileScript.
func scriptDetail(params json.RawMessage) string {
	ps := exactParams(params)
	text := ""
	for _, key := range []string{"expression", "functionDeclaration"} {
		if json.Unmarshal(ps[key], &text) == nil && text != "" {
			break
		}
	}
	if text == "" {
		var id string
		if json.Unmarshal(ps["scriptId"], &id) == nil && id != "" {
			return "script " + placeholder.ReplaceAllString(id, "avs_****")
		}
		return ""
	}
	n := utf8.RuneCountInString(text)
	text = placeholder.ReplaceAllString(text, "avs_****")
	text = strings.Join(strings.Fields(text), " ")
	if r := []rune(text); len(r) > ScriptDetailChars {
		text = string(r[:ScriptDetailChars])
	}
	return strconv.Itoa(n) + " chars: " + text
}
