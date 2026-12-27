package client

import (
	"bytes"
	"fmt"
	"io"
	"unicode"
	"unicode/utf16"
	"unicode/utf8"
)

// draws is false for a character that a terminal could follow in place of showing it: control, format and
// direction characters, and the separators of lines and paragraphs.
func draws(char rune) bool { return !unicode.In(char, unicode.Cc, unicode.Cf, unicode.Zl, unicode.Zp) }

// Clean shows the bytes of a program to a person. Every character that does not draw becomes an escape such as
// `\u{1B}`; a line feed and a tab stay, and a carriage return before a line feed goes. So the program cannot move
// the cursor, rename the window, write to the clipboard or type as if it were the person.
type Clean struct {
	w    io.Writer
	rest []byte // the beginning of a character, or a carriage return, whose next byte has not come
}

// NewClean gives a filter in front of w.
func NewClean(w io.Writer) *Clean { return &Clean{w: w} }

func (c *Clean) Write(p []byte) (int, error) {
	data := append(c.rest, p...)
	c.rest = nil
	return len(p), c.show(data, false)
}

// Close shows what is left. It does not close what is behind the filter.
func (c *Clean) Close() error {
	data := c.rest
	c.rest = nil
	return c.show(data, true)
}

func (c *Clean) show(data []byte, last bool) error {
	var out bytes.Buffer
	for len(data) > 0 {
		if !last && (!utf8.FullRune(data) || len(data) == 1 && data[0] == '\r') {
			c.rest = bytes.Clone(data)
			break
		}
		char, size := utf8.DecodeRune(data)
		switch {
		case char == utf8.RuneError && size == 1:
			fmt.Fprintf(&out, `\x{%02X}`, data[0])
		case char == '\r' && len(data) > 1 && data[1] == '\n':
		case char == '\n' || char == '\t' || draws(char):
			out.WriteRune(char)
		default:
			fmt.Fprintf(&out, `\u{%X}`, char)
		}
		data = data[size:]
	}
	_, err := c.w.Write(out.Bytes())
	return err
}

// CleanJSON writes every character of a JSON text that does not draw as an escape of JSON. The value stays the same.
// The library escapes the first 32 only, and U+009B alone begins a sequence of a terminal.
func CleanJSON(text []byte) []byte {
	var out bytes.Buffer
	for len(text) > 0 {
		char, size := utf8.DecodeRune(text)
		switch {
		case char == utf8.RuneError && size == 1:
			out.WriteString(`\ufffd`)
		case char < 0x20 || draws(char): // below 0x20 only the white space between values can stand here
			out.Write(text[:size])
		case char > 0xFFFF:
			a, b := utf16.EncodeRune(char)
			fmt.Fprintf(&out, `\u%04x\u%04x`, a, b)
		default:
			fmt.Fprintf(&out, `\u%04x`, char)
		}
		text = text[size:]
	}
	return out.Bytes()
}
