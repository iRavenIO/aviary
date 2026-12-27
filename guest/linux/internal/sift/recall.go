package sift

import (
	"errors"
	"fmt"
	"io"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Recall exit codes.
const (
	RecallOK      = 0
	RecallMissing = 1 // no entry with the id, a bad id, a broken entry, or no line matched --grep
	RecallUsage   = 2
)

// RecallBytes is the most `recall` prints in one call. It is under the cap (TextLimit) and under
// the 30,000 characters Claude Code shows whole, so a part is never cut again.
const RecallBytes = 24 << 10

const recallUsage = "usage: aviary-sift recall <id> [--from N] [--lines N] [--grep PATTERN] | [--bytes A-B]\n" +
	"  Prints at most 24 KiB; a last line then says how to get the next part.\n" +
	"  --from N: start at line N (the first is 1). --lines N: at most N lines.\n" +
	"  --grep PATTERN: only the lines that match the regular expression, as N:line.\n" +
	"  --bytes A-B: bytes A to B (from 0, both included), for one very long line."

// Recall is `aviary-sift recall <id> [--from N] [--lines N] [--grep PATTERN] | [--bytes A-B]`. It prints the stored output of id, or a part of it, and never more than
// RecallBytes: then its last line says how to get the next part. --grep numbers
// its lines like grep -n, so a match can be read on with --from; a --grep with no match exits 1,
// like grep; --bytes cannot be mixed with the line options.
func Recall(args []string, dir string, stdout, stderr io.Writer) int {
	usage := func() int {
		_, _ = fmt.Fprintln(stderr, recallUsage)
		return RecallUsage
	}
	if len(args) == 0 || args[0] != "recall" {
		return usage()
	}
	var id, pattern string
	from, count := 1, -1
	grep, lineOpts := false, false
	byteFrom, byteTo, bytesOpt := 0, 0, false
	number := func(v string) (int, bool) {
		n, err := strconv.Atoi(v)
		return n, err == nil && n >= 0
	}
	rest := args[1:]
	for i := 0; i < len(rest); i++ {
		arg := rest[i]
		if !strings.HasPrefix(arg, "--") {
			if id != "" {
				return usage()
			}
			id = arg
			continue
		}
		name, value, inline := strings.Cut(arg, "=")
		if !inline {
			if i+1 >= len(rest) {
				return usage()
			}
			i++
			value = rest[i]
		}
		ok := true
		switch name {
		case "--from":
			from, ok = number(value)
			ok = ok && from >= 1
			lineOpts = true
		case "--lines":
			count, ok = number(value)
			lineOpts = true
		case "--grep":
			pattern, grep, lineOpts = value, true, true
		case "--bytes":
			a, b, found := strings.Cut(value, "-")
			var okA, okB bool
			byteFrom, okA = number(a)
			byteTo, okB = number(b)
			ok = found && okA && okB && byteFrom <= byteTo
			bytesOpt = true
		default:
			ok = false
		}
		if !ok {
			return usage()
		}
	}
	if id == "" || (bytesOpt && lineOpts) {
		return usage()
	}
	var re *regexp.Regexp
	if grep {
		var err error
		if re, err = regexp.Compile(pattern); err != nil {
			_, _ = fmt.Fprintf(stderr, "aviary-sift: --grep: %v\n", err)
			return RecallUsage
		}
	}
	if !ValidID(id) {
		_, _ = fmt.Fprintf(stderr, "aviary-sift: %q is not a valid id\n", id)
		return RecallMissing
	}
	text, err := NewStore(dir).Get(id)
	if err != nil {
		switch {
		case errors.Is(err, ErrNotFound):
			_, _ = fmt.Fprintf(stderr, "aviary-sift: no stored output with id %s (it may have been removed: the store keeps the last %d)\n", id, MaxEntries)
		case errors.Is(err, ErrCorrupt):
			_, _ = fmt.Fprintf(stderr, "aviary-sift: the stored output %s cannot be read\n", id)
		default:
			_, _ = fmt.Fprintf(stderr, "aviary-sift: the store is not safe to read: %v\n", err)
		}
		return RecallMissing
	}
	if bytesOpt {
		_, _ = io.WriteString(stdout, recallBytes(id, text, byteFrom, byteTo))
		return RecallOK
	}
	out, matched := recallLines(id, text, from, count, re)
	_, _ = io.WriteString(stdout, out)
	if grep && !matched {
		return RecallMissing
	}
	return RecallOK
}

// next is the last line of a part that stopped at RecallBytes.
func next(id, how string) string {
	return "[aviary-sift: stopped at " + strconv.Itoa(RecallBytes) + " bytes. Next part: aviary-sift recall " + id + " " + how + "]\n"
}

// runeEnd moves n back to the start of a UTF-8 character of text.
func runeEnd(text string, n int) int {
	for n > 0 && n < len(text) && !utf8.RuneStart(text[n]) {
		n--
	}
	return n
}

// recallBytes prints bytes a to b of text, at most RecallBytes of them.
func recallBytes(id, text string, a, b int) string {
	if a >= len(text) {
		return ""
	}
	end := min(b+1, len(text))
	if end-a <= RecallBytes {
		return text[a:end]
	}
	stop := runeEnd(text, a+RecallBytes)
	if stop <= a {
		stop = a + RecallBytes
	}
	return text[a:stop] + "\n" + next(id, "--bytes "+strconv.Itoa(stop)+"-"+strconv.Itoa(b))
}

// recallLines prints the lines from..from+count-1 (count < 0: to the end) that match re (nil:
// all), at most RecallBytes. It returns whether a line matched.
func recallLines(id, text string, from, count int, re *regexp.Regexp) (string, bool) {
	if re == nil && from == 1 && count < 0 && len(text) <= RecallBytes {
		return text, false
	}
	var b strings.Builder
	matched := false
	lineNo, offset := 0, 0
	printed := 0
	for offset < len(text) {
		lineNo++
		end := strings.IndexByte(text[offset:], '\n')
		if end < 0 {
			end = len(text)
		} else {
			end += offset
		}
		line, start := text[offset:end], offset
		offset = end + 1
		if lineNo < from {
			continue
		}
		if count >= 0 && printed >= count {
			break
		}
		if re != nil && !re.MatchString(line) {
			continue
		}
		matched = true
		prefix := ""
		if re != nil {
			prefix = strconv.Itoa(lineNo) + ":"
		}
		entry := prefix + line + "\n"
		if b.Len()+len(entry) > RecallBytes {
			if b.Len() == 0 {
				// One line longer than a part: print its start and point at the bytes.
				stop := runeEnd(text, start+RecallBytes-len(prefix))
				b.WriteString(prefix + text[start:stop] + "\n")
				b.WriteString(next(id, "--bytes "+strconv.Itoa(stop)+"-"+strconv.Itoa(end-1)+" (the rest of line "+strconv.Itoa(lineNo)+"), then --from "+strconv.Itoa(lineNo+1)))
				return b.String(), matched
			}
			how := "--from " + strconv.Itoa(lineNo)
			if re != nil {
				how += " --grep '" + strings.ReplaceAll(re.String(), "'", `'\''`) + "'"
			}
			if count >= 0 {
				how += " --lines " + strconv.Itoa(count-printed)
			}
			b.WriteString(next(id, how))
			return b.String(), matched
		}
		b.WriteString(entry)
		printed++
	}
	return b.String(), matched
}
