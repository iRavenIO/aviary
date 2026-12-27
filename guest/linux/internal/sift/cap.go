package sift

import (
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// TextLimit is the largest text kept whole. 32 KiB.
	TextLimit = 32 * 1024
	// KeepBytes is what stays of a longer text at its start and at its end.
	KeepBytes = 12 * 1024
)

// Cut returns text unchanged when it holds at most TextLimit bytes.
// Otherwise it returns the first and the last KeepBytes (fewer when a UTF-8
// character would be split) with the line "[Aviary cut N bytes of this
// output]" between them, N being the bytes left out, and true.
func Cut(text string) (string, bool) {
	head, tail, ok := cutPoints(text)
	if !ok {
		return text, false
	}
	// The line has a line break on each side.
	return text[:head] + "\n[Aviary cut " + strconv.Itoa(tail-head) + " bytes of this output]\n" + text[tail:], true
}

// cutPoints gives the end of the kept start and the start of the kept end.
func cutPoints(text string) (head, tail int, ok bool) {
	if len(text) <= TextLimit {
		return 0, 0, false
	}
	head = KeepBytes
	for head > 0 && !utf8.RuneStart(text[head]) {
		head--
	}
	tail = len(text) - KeepBytes
	for tail < len(text) && !utf8.RuneStart(text[tail]) {
		tail++
	}
	return head, tail, true
}

// capPass is the cap as a pass: the lines it leaves out are the line breaks in the cut part.
func capPass(text string) (string, int) {
	head, tail, ok := cutPoints(text)
	if !ok {
		return text, 0
	}
	out, _ := Cut(text)
	return out, strings.Count(text[head:tail], "\n")
}

// capLost is capPass that also says whether it left text out.
func capLost(text string) (string, int, bool) {
	out, left := capPass(text)
	return out, left, out != text
}
