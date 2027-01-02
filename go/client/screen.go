package client

import (
	"bytes"
	"io"
	"strings"
	"unicode/utf8"
)

// Screen lets the output of a program with a terminal through to a terminal: text, colours and the cursor, and nothing that
// reaches beyond the picture. It writes to the clipboard never, asks the terminal nothing about its title, and takes only
// cleaned titles and links to http and https. The rules and the cases of the test are those of the filter on a Mac
// (shared/AviaryKit/Sources/AviaryKit/Terminal/TerminalFilter.swift), which says why each of them is there.
//
// The program is not trusted, so no byte passes that was not classified, and each sequence that passes is written anew. How
// the output is cut into writes makes no difference.
type Screen struct {
	w    io.Writer
	mode screenMode
	// held is, in ground, the unfinished character; in csi and in str the bytes after the introducer.
	held       []byte
	need       int
	low, high  byte
	osc        bool
	discarding bool
	out        []byte
}

type screenMode int

const (
	ground screenMode = iota
	escape
	escapeMore
	csi
	csiDiscard
	str
	strEscape
)

const (
	// mostHeld is the most bytes of an unfinished sequence that are kept. A longer one is dropped up to its end.
	mostHeld  = 4096
	mostTitle = 256

	esc, bel, can, sub = 0x1b, 0x07, 0x18, 0x1a
)

// NewScreen gives a filter before w.
func NewScreen(w io.Writer) *Screen { return &Screen{w: w} }

// Write implements [io.Writer].
func (s *Screen) Write(p []byte) (int, error) {
	s.out = s.out[:0]
	for _, b := range p {
		s.step(b)
	}
	if len(s.out) == 0 {
		return len(p), nil
	}
	if _, err := s.w.Write(s.out); err != nil {
		return 0, err
	}
	return len(p), nil
}

// Reset drops what is unfinished: a part of the output is missing here.
func (s *Screen) Reset() { *s = Screen{w: s.w} }

func (s *Screen) step(b byte) {
	more, lead := false, false
	if s.need > 0 {
		if b >= s.low && b <= s.high {
			s.need--
			s.low, s.high, more = 0x80, 0xbf, true
		} else {
			s.need = 0
		}
	}
	if !more {
		begin := func(n int, low, high byte) { s.need, s.low, s.high = n, low, high }
		switch {
		case b >= 0xc2 && b <= 0xdf:
			begin(1, 0x80, 0xbf)
		case b == 0xe0:
			begin(2, 0xa0, 0xbf)
		case b == 0xed:
			begin(2, 0x80, 0x9f)
		case b >= 0xe1 && b <= 0xef:
			begin(2, 0x80, 0xbf)
		case b == 0xf0:
			begin(3, 0x90, 0xbf)
		case b >= 0xf1 && b <= 0xf3:
			begin(3, 0x80, 0xbf)
		case b == 0xf4:
			begin(3, 0x80, 0x8f)
		}
		lead = s.need > 0
	}
	switch s.mode {
	case ground:
		s.ground(b, more, lead)
	case escape:
		s.escape(b, more, lead)
	case escapeMore:
		s.escapeMore(b, more, lead)
	case csi:
		s.csi(b, more, lead)
	case csiDiscard:
		switch {
		case b >= 0x20 && b <= 0x3f:
		case b >= 0x40 && b <= 0x7e, b == can, b == sub:
			s.mode = ground
		case b == esc:
			s.mode = escape
		default:
			s.back(b, more, lead)
		}
	case str:
		s.str(b, more, lead)
	case strEscape:
		if b == '\\' {
			s.finish(false)
			return
		}
		s.end()
		s.mode = escape
		s.escape(b, more, lead)
	}
}

// to changes the mode and drops what was held.
func (s *Screen) to(m screenMode) { s.held, s.mode = s.held[:0], m }

// back ends a sequence at a byte that does not belong to it, and takes the byte as text.
func (s *Screen) back(b byte, more, lead bool) {
	s.to(ground)
	s.ground(b, more, lead)
}

func (s *Screen) ground(b byte, more, lead bool) {
	if more {
		s.held = append(s.held, b)
		if s.need == 0 {
			if len(s.held) != 2 || s.held[0] != 0xc2 || s.held[1] >= 0xa0 { // else a C1 control, written as a character
				s.out = append(s.out, s.held...)
			}
			s.held = s.held[:0]
		}
		return
	}
	s.held = s.held[:0]
	switch {
	case lead:
		s.held = append(s.held, b)
	case b == esc:
		s.mode = escape
	case b == 0x9b:
		s.to(csi)
	case b == 0x9d:
		s.begin(true)
	case b == 0x90, b == 0x98, b == 0x9e, b == 0x9f:
		s.begin(false)
	case b <= 0x7f:
		s.out = append(s.out, b)
	}
}

func (s *Screen) begin(osc bool) {
	s.to(str)
	s.osc, s.discarding = osc, !osc
}

func (s *Screen) escape(b byte, more, lead bool) {
	switch {
	case b == '[':
		s.to(csi)
	case b == ']':
		s.begin(true)
	case b == 'P', b == '_', b == '^', b == 'X':
		s.begin(false)
	case b == '\\', b == can, b == sub:
		s.mode = ground
	case b >= 0x20 && b <= 0x2f:
		s.to(escapeMore)
		s.held = append(s.held, b)
	case b >= 0x30 && b <= 0x7e:
		s.out = append(s.out, esc, b)
		s.mode = ground
	case b == esc:
	default: // the ESC is dropped and never written alone: a later byte could join it
		s.mode = ground
		s.ground(b, more, lead)
	}
}

func (s *Screen) escapeMore(b byte, more, lead bool) {
	switch {
	case b >= 0x20 && b <= 0x2f:
		s.keep(b)
	case b >= 0x30 && b <= 0x7e:
		// These change how a terminal reads the bytes that passed here as text.
		if s.held[0] != '%' && (string(s.held) != " " || b != 'F' && b != 'G') {
			s.out = append(append(append(s.out, esc), s.held...), b)
		}
		s.to(ground)
	case b == can, b == sub:
		s.to(ground)
	case b == esc:
		s.to(escape)
	default:
		s.back(b, more, lead)
	}
}

func (s *Screen) csi(b byte, more, lead bool) {
	switch {
	case b >= 0x20 && b <= 0x3f:
		s.keep(b)
	case b >= 0x40 && b <= 0x7e:
		if b != 't' || !asksTitle(s.held) {
			s.out = append(append(append(s.out, esc, '['), s.held...), b)
		}
		s.to(ground)
	case b == can, b == sub:
		s.to(ground)
	case b == esc:
		s.to(escape)
	default:
		s.back(b, more, lead)
	}
}

func (s *Screen) keep(b byte) {
	if len(s.held) >= mostHeld-2 {
		s.to(csiDiscard)
		return
	}
	s.held = append(s.held, b)
}

// asksTitle says whether the first number of a `t` sequence is 20 or 21: the terminal would type its title as if it were
// the person.
func asksTitle(params []byte) bool {
	value, digit := 0, false
	for _, b := range params {
		if b >= '0' && b <= '9' {
			digit, value = true, min(value*10+int(b-'0'), 100_000)
		} else if digit || b == ':' || b == ';' {
			break
		}
	}
	return digit && (value == 20 || value == 21)
}

func (s *Screen) str(b byte, more, lead bool) {
	switch {
	case more, lead:
		s.collect(b)
	case b == bel:
		if s.osc {
			s.finish(true)
		}
	case b == 0x9c:
		s.finish(false)
	case b == can, b == sub:
		s.end()
	case b == esc:
		s.mode = strEscape
	case b >= 0x80 && b <= 0x9f:
		s.end()
		s.ground(b, false, false)
	default:
		s.collect(b)
	}
}

func (s *Screen) collect(b byte) {
	switch {
	case s.discarding:
	case len(s.held) >= mostHeld-2:
		s.held, s.discarding = s.held[:0], true
	default:
		s.held = append(s.held, b)
	}
}

func (s *Screen) end() {
	s.to(ground)
	s.discarding = false
}

func (s *Screen) finish(byBell bool) {
	if s.osc && !s.discarding {
		last := []byte{esc, '\\'}
		if byBell {
			last = []byte{bel}
		}
		s.command(last)
	}
	s.end()
}

func (s *Screen) command(last []byte) {
	command, rest, ok := bytes.Cut(s.held, []byte(";"))
	if !ok {
		return
	}
	switch string(command) {
	case "0", "1", "2":
		s.out = append(append(append(s.out, esc, ']'), command...), ';')
		s.out = append(s.out, title(rest)...)
	case "8":
		params, target, ok := bytes.Cut(rest, []byte(";"))
		if !ok || !linkParams(params) || !linkTarget(target) {
			return
		}
		s.out = append(append(append(s.out, esc, ']', '8', ';'), params...), ';')
		s.out = append(s.out, target...)
	default:
		return
	}
	s.out = append(s.out, last...)
}

// linkParams takes none, or one id.
func linkParams(p []byte) bool {
	id, ok := bytes.CutPrefix(p, []byte("id="))
	return len(p) == 0 || ok && len(id) > 0 && len(id) <= 64 && !bytes.ContainsFunc(id, func(r rune) bool {
		return (r < '0' || r > '9') && (r < 'A' || r > 'Z') && (r < 'a' || r > 'z') && r != '.' && r != '_' && r != '-'
	})
}

// linkTarget takes none, which ends a link, or an http or https address with a host.
func linkTarget(target []byte) bool {
	if len(target) == 0 {
		return true
	}
	for _, b := range target {
		if b < 0x21 || b > 0x7e {
			return false
		}
	}
	start := strings.ToLower(string(target[:min(len(target), 8)]))
	return start == "https://" && len(target) > 8 || strings.HasPrefix(start, "http://") && len(target) > 7
}

// title gives the characters of a title that only draw, at most mostTitle of them.
func title(raw []byte) (out []byte) {
	n := 0
	for len(raw) > 0 && n < mostTitle {
		r, size := utf8.DecodeRune(raw)
		if raw = raw[size:]; r < 0x20 || r >= 0x7f && r <= 0x9f || r == 0x061c || r == 0x200e || r == 0x200f || r >= 0x2028 && r <= 0x202e ||
			r >= 0x2066 && r <= 0x2069 || r == 0xfeff || r >= 0xfff9 && r <= 0xfffb {
			continue
		}
		out = utf8.AppendRune(out, r)
		n++
	}
	return out
}
