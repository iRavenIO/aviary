package streamread

import "bytes"

// Sink is what the server-sent events reader needs from its decoder. The
// decoder owns the byte budget and the notes; the reader owns the framing.
type Sink interface {
	// Off reports whether the decoder stopped.
	Off() bool
	// Hold appends p to *dst within the decoder's byte budget. It reports
	// false when the budget is out.
	Hold(dst *[]byte, p []byte) bool
	// Give returns n held bytes to the budget.
	Give(n int)
	// Drop returns the bytes of *dst to the budget and sets it to nil.
	Drop(dst *[]byte)
	// TooLong stops the decoder because a line or an event is over the limit.
	TooLong(reason string)
	// OverBudget stops the decoder because the budget is out.
	OverBudget()
	// Event handles the data of one event. The reader gives its bytes back
	// to the budget after the call.
	Event(data []byte)
}

// SSE splits an answer into lines (LF, CR LF or CR) and dispatches an event
// at each empty line, as the server-sent events format says. A line or an
// event over MaxLine ends the decoding.
type SSE struct {
	// MaxLine is the longest line and the longest event data.
	MaxLine int

	line    []byte
	skipLF  bool
	data    []byte
	hasData bool
}

// Pending reports whether a line or an event is open.
func (s *SSE) Pending() bool { return len(s.line) > 0 || s.hasData }

// Reset forgets what the reader holds without giving it back: the caller
// frees its whole budget share at once.
func (s *SSE) Reset() { s.line, s.data = nil, nil }

// Feed reads the next bytes of the answer.
func (s *SSE) Feed(p []byte, k Sink) {
	for len(p) > 0 && !k.Off() {
		if s.skipLF {
			s.skipLF = false
			if p[0] == '\n' {
				p = p[1:]
				continue
			}
		}
		i := bytes.IndexAny(p, "\r\n")
		if i < 0 {
			s.addLine(p, k)
			return
		}
		s.addLine(p[:i], k)
		if k.Off() {
			return
		}
		s.endLine(k)
		s.skipLF = p[i] == '\r'
		p = p[i+1:]
	}
}

func (s *SSE) addLine(p []byte, k Sink) {
	if len(s.line)+len(p) > s.MaxLine {
		k.TooLong("a server-sent line is longer than the limit")
		k.Drop(&s.line)
		return
	}
	if !k.Hold(&s.line, p) {
		k.OverBudget()
	}
}

func (s *SSE) endLine(k Sink) {
	line := s.line
	defer func() {
		k.Give(len(line))
		s.line = s.line[:0]
	}()
	if len(line) == 0 {
		s.dispatch(k)
		return
	}
	if line[0] == ':' {
		return
	}
	name, val := line, []byte(nil)
	if i := bytes.IndexByte(line, ':'); i >= 0 {
		name, val = line[:i], line[i+1:]
		if len(val) > 0 && val[0] == ' ' {
			val = val[1:]
		}
	}
	if string(name) != "data" {
		return
	}
	if s.hasData {
		if len(s.data)+1+len(val) > s.MaxLine {
			k.TooLong("a server-sent event is longer than the limit")
			return
		}
		if !k.Hold(&s.data, []byte{'\n'}) {
			k.OverBudget()
			return
		}
	}
	s.hasData = true
	if !k.Hold(&s.data, val) {
		k.OverBudget()
	}
}

func (s *SSE) dispatch(k Sink) {
	if !s.hasData {
		return
	}
	data := s.data
	s.hasData = false
	s.data = nil
	k.Event(data)
	k.Give(len(data))
}
