package sift

import (
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// maxLine is the longest line kept whole, in bytes.
	maxLine = 2000
	// lineHead and lineTail are what stays of a longer line, at its start and its end.
	lineHead = 1000
	lineTail = 500
	// minRepeat is the shortest run of equal lines that becomes one line and a count.
	minRepeat = 3
	// repeatNote starts the line that stands for a run of equal lines.
	repeatNote = "[Aviary: the line above repeats "
	// maxColumn bounds a cursor move (CSI G), so a crafted move cannot make a huge line.
	maxColumn = 4096
)

// errorText is the generic error set: text that is never dropped by the generic pass when a
// redraw overwrites it or an unterminated OSC would eat it.
var errorText = regexp.MustCompile(`(?i)error|fatal|fail|panic|exception|traceback|denied|abort`)

// generic is the generic pass: it applies the redraws of a line (carriage return and erase in
// line), removes the other terminal control sequences, turns a run of equal lines into one line
// and a count, shortens a line over maxLine bytes and joins runs of blank lines. A text with a
// NUL byte or that is not UTF-8 is left alone. It returns the number of source lines the reader
// no longer sees. Its time is linear in the size of the text, and its memory beyond the output is
// bounded by the longest line.
func generic(text string) (string, int) {
	out, left, _ := genericLost(text)
	return out, left
}

// genericLost is generic that also says whether any text was left out (lines, overwritten or
// erased text, the cut part of a long line), as opposed to only control sequences removed.
// One round only, so that two different long lines whose cut forms are equal
// are never taken for a repeat (repeats are compared on the whole line, before the cut).
func genericLost(text string) (string, int, bool) {
	if text == "" || strings.IndexByte(text, 0) >= 0 || !utf8.ValidString(text) {
		return text, 0, false
	}
	trailing := strings.HasSuffix(text, "\n")
	if trailing {
		text = text[:len(text)-1]
	}
	left := 0
	lost := false
	var out strings.Builder
	out.Grow(len(text) + 1)
	first := true
	emit := func(line string) {
		if !first {
			out.WriteByte('\n')
		}
		first = false
		if len(line) > maxLine {
			lost = true
		}
		out.WriteString(cutLine(line))
	}

	// `run` is the pending run of equal lines, `blanks` the pending run of blank lines.
	var (
		runLine    string
		runLen     int
		blanks     int
		firstBlank string
	)
	flushRun := func() {
		if runLen == 0 {
			return
		}
		emit(runLine)
		if runLen >= minRepeat {
			emit(repeatNote + strconv.Itoa(runLen-1) + " more times]")
			left += runLen - 1
			lost = true
		} else {
			for i := 1; i < runLen; i++ {
				emit(runLine)
			}
		}
		runLen = 0
	}
	flushBlanks := func() {
		if blanks == 0 {
			return
		}
		emit(firstBlank)
		if blanks > 1 {
			left += blanks - 1
			lost = true
		}
		blanks = 0
	}
	feed := func(line string) {
		if strings.TrimSpace(line) == "" {
			flushRun()
			if blanks == 0 {
				firstBlank = line
			}
			blanks++
			return
		}
		flushBlanks()
		if runLen > 0 && line == runLine {
			runLen++
			return
		}
		flushRun()
		runLine, runLen = line, 1
	}
	rest := text
	for {
		var line string
		i := strings.IndexByte(rest, '\n')
		if i < 0 {
			line, rest = rest, ""
		} else {
			line, rest = rest[:i], rest[i+1:]
		}
		final, n, l := cleanLine(line, feed)
		left += n
		lost = lost || l
		feed(final)
		if i < 0 {
			break
		}
	}
	flushRun()
	flushBlanks()
	result := out.String()
	if trailing {
		result += "\n"
	}
	return result, left, lost
}

// needsClean tells whether a line holds a control character other than tab.
func needsClean(line string) bool {
	for i := 0; i < len(line); i++ {
		if c := line[i]; c < 0x20 && c != '\t' || c == 0x7f {
			return true
		}
	}
	return false
}

// cleanLine gives the last state of one line as a terminal would show it. A carriage return
// moves to the first column and a later write overlays the earlier text; CSI K (0, 1, 2) erases
// in the line and CSI G moves to a column; every other escape sequence and C0 character is
// removed. A "\r" at the end (a "\r\n" line end) is a plain end. Text that a redraw overwrites
// and that matches errorText is given to keep, in order, as a line of its own; any other
// overwritten or erased text counts as one line left out per overwritten write. An OSC (or other
// string form) with no end before the line ends eats at most the rest of the line: that text is
// kept when it matches errorText and counts as left out otherwise. Memory: the screen of one
// line and the one pending write, never a slice of writes.
func cleanLine(line string, keep func(string)) (string, int, bool) {
	out, left, lost, _ := cleanSteps(line, keep)
	return out, left, lost
}

// cleanSteps is cleanLine that also gives the screen cells it went over, for the test that the
// work is linear. A line of moves and erases that costs more than cleanBudget is left as it is.
func cleanSteps(line string, keep func(string)) (string, int, bool, int) {
	line = strings.TrimSuffix(line, "\r")
	if !needsClean(line) {
		return line, 0, false, 0
	}
	steps, budget := 0, cleanBudget(len(line))
	var (
		cur     []rune
		col     int
		left    int
		lost    bool
		erased  bool // text was erased by CSI K that no overwritten write accounts for
		moved   bool // an erase or a cursor move happened: trailing blanks are not text
		seg     strings.Builder
		pending string // the write before the last carriage return, not yet overwritten
		counted bool   // pending was judged already
	)
	// overwrite judges the pending write once the screen changes over it.
	overwrite := func() {
		if pending == "" || counted {
			return
		}
		counted = true
		if errorText.MatchString(pending) {
			keep(pending)
			return
		}
		left++
		lost = true
	}
	segFrom := 0 // where the write in seg starts on the line
	put := func(r rune) {
		overwrite()
		if seg.Len() == 0 {
			segFrom = col
		}
		steps += max(col-len(cur), 0)
		for col > len(cur) {
			cur = append(cur, ' ')
		}
		if col < len(cur) {
			cur[col] = r
		} else {
			cur = append(cur, r)
		}
		col++
		seg.WriteRune(r)
	}
	erase := func(from, to int) { // [from, to) of cur, to spaces
		to = min(to, len(cur))
		steps += max(to-from, 0)
		damaged := false
		for k := from; k < to; k++ {
			if cur[k] != ' ' {
				damaged = true
				cur[k] = ' '
			}
		}
		moved = true
		if !damaged {
			return
		}
		// Erased text is accounted for by the pending write it belongs to, or else counts
		// once for the line. The write on the screen is judged against the error set, once.
		unaccounted := pending == "" || counted
		overwrite()
		if seg.Len() > 0 && (to <= segFrom || from >= col) {
			return // only older text went: the write in seg is still on the screen
		}
		if s := seg.String(); errorText.MatchString(s) {
			keep(s)
		} else if unaccounted {
			erased = true
		}
		seg.Reset()
	}
	// newWrite makes the text written so far the one a later write overlays.
	newWrite := func() {
		if s := seg.String(); s != "" {
			pending, counted = s, false
		}
		seg.Reset()
	}
	for i := 0; i < len(line); {
		if steps > budget {
			return line, 0, false, steps
		}
		c := line[i]
		switch {
		case c == '\r':
			newWrite()
			col = 0
			i++
		case c == 0x1b:
			j := skipEscape(line, i)
			body := line[i:j]
			switch {
			case len(body) >= 3 && body[1] == '[':
				params, final := body[2:len(body)-1], body[len(body)-1]
				switch final {
				case 'K', 'J': // in one line, an erase of the screen is an erase of the line
					switch params {
					case "", "0":
						erase(col, len(cur))
						if col < len(cur) {
							cur = cur[:col]
						}
					case "1":
						erase(0, col+1)
					case "2", "3":
						erase(0, len(cur))
						cur = cur[:0]
					}
				case 'G':
					n, err := strconv.Atoi(params)
					if params == "" {
						n, err = 1, nil
					}
					if err == nil && n >= 1 {
						n = min(n-1, maxColumn)
						if n < col { // what follows overlays the text, as after "\r"
							newWrite()
						}
						col = n
						moved = true
					}
				}
			case len(body) >= 2 && strings.IndexByte("]PX^_", body[1]) >= 0 && !stringEnded(body):
				// An unterminated string form: it ate the rest of the line.
				if text := body[2:]; strings.TrimSpace(text) != "" {
					if errorText.MatchString(text) {
						for _, r := range text {
							if r >= 0x20 || r == '\t' {
								put(r)
							}
						}
					} else {
						left++
						lost = true
					}
				}
			}
			i = j
		case c < 0x20 && c != '\t' || c == 0x7f:
			i++
		default:
			r, size := utf8.DecodeRuneInString(line[i:])
			put(r)
			i += size
		}
	}
	if erased {
		left++
		lost = true
	}
	out := string(cur)
	if moved {
		out = strings.TrimRight(out, " ")
	}
	return out, left, lost, steps
}

func cleanBudget(n int) int { return 4*n + 2*maxColumn }

// stringEnded tells whether an escape string form ends with BEL or ST.
func stringEnded(body string) bool {
	return strings.HasSuffix(body, "\x07") || strings.HasSuffix(body, "\x1b\\")
}

// skipEscape returns the index after the escape sequence that starts at s[i] (an ESC). A
// malformed sequence ends before the first byte that does not belong to it.
func skipEscape(s string, i int) int {
	j := i + 1
	if j >= len(s) {
		return j
	}
	switch c := s[j]; {
	case c == '[': // CSI: parameters, intermediates, one final byte
		k := j + 1
		for k < len(s) && s[k] >= 0x30 && s[k] <= 0x3f {
			k++
		}
		for k < len(s) && s[k] >= 0x20 && s[k] <= 0x2f {
			k++
		}
		if k < len(s) && s[k] >= 0x40 && s[k] <= 0x7e {
			return k + 1
		}
		return k
	case c == ']' || c == 'P' || c == 'X' || c == '^' || c == '_':
		// OSC and the other string forms end with BEL or ST (ESC \). A string that has no end
		// before the line ends stops there, so it cannot swallow the rest of the output.
		for k := j + 1; k < len(s); k++ {
			switch {
			case s[k] == 0x07:
				return k + 1
			case s[k] == 0x1b && k+1 < len(s) && s[k+1] == '\\':
				return k + 2
			case s[k] == '\n':
				return k
			}
		}
		return len(s)
	case c >= 0x20 && c <= 0x2f: // intermediates, then one final byte
		k := j
		for k < len(s) && s[k] >= 0x20 && s[k] <= 0x2f {
			k++
		}
		if k < len(s) && s[k] >= 0x30 && s[k] <= 0x7e {
			return k + 1
		}
		return k
	case c >= 0x30 && c <= 0x7e: // a two-byte form
		return j + 1
	}
	return j
}

// cutLine shortens a line over maxLine bytes to its start and its end with a count, cut on rune
// boundaries.
func cutLine(line string) string {
	if len(line) <= maxLine {
		return line
	}
	head := lineHead
	for head > 0 && !utf8.RuneStart(line[head]) {
		head--
	}
	tail := len(line) - lineTail
	for tail < len(line) && !utf8.RuneStart(line[tail]) {
		tail++
	}
	return line[:head] + " [Aviary cut " + strconv.Itoa(tail-head) + " bytes of this line] " + line[tail:]
}
