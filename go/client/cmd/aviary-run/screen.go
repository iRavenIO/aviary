package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/record"
)

// screen keeps apart what this program says and what the program of the run writes. On a terminal every line of
// the run begins with `| `, and a line of this program never does. So the run cannot speak in its name.
type screen struct {
	mu          sync.Mutex
	out, err    io.Writer
	marked      bool // out is a terminal
	json, raw   bool
	line        marker // the last line on the terminal, and whose it is
	owner       *lines
	filters     []*client.Clean
	writeFailed error
}

func newScreen(out, err io.Writer) *screen {
	s := &screen{out: out, err: err}
	if f, ok := out.(*os.File); ok {
		info, e := f.Stat()
		s.marked = e == nil && info.Mode()&os.ModeCharDevice != 0
	}
	return s
}

// say writes a line of this program, on the error output.
func (s *screen) say(format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.line.open {
		_, _ = fmt.Fprintln(s.err)
		s.line = marker{}
	}
	_, _ = fmt.Fprintln(s.err, "aviary-run: "+record.Show(fmt.Sprintf(format, args...)))
}

// answer writes a line of the answer on the output. Its texts went through [record.Show] or [record.Quote].
func (s *screen) answer(format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, err := fmt.Fprintf(s.out, format+"\n", args...); err != nil && s.writeFailed == nil {
		s.writeFailed = err
	}
}

// object writes one JSON text on one line.
func (s *screen) object(value any) {
	text, err := json.Marshal(value)
	if err != nil {
		s.writeFailed = err
		return
	}
	s.answer("%s", client.CleanJSON(text))
}

// program gives a writer for one output of the run.
func (s *screen) program(name string) io.Writer {
	if s.json {
		return writer(func(p []byte) (int, error) {
			s.object(map[string]any{"event": name, "bytes": p})
			return len(p), s.writeFailed
		})
	}
	to, marked := s.out, s.marked
	if name == "error_output" {
		to, marked = s.err, true
	}
	if s.raw {
		return s.locked(to)
	}
	if marked {
		to = &lines{s: s, w: to}
	} else {
		to = s.locked(to)
	}
	filter := client.NewClean(to)
	s.filters = append(s.filters, filter)
	return filter
}

func (s *screen) locked(to io.Writer) io.Writer {
	return writer(func(p []byte) (int, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		return to.Write(p)
	})
}

// close shows what the filters still hold.
func (s *screen) close() error {
	for _, f := range s.filters {
		if err := f.Close(); err != nil && s.writeFailed == nil {
			s.writeFailed = err
		}
	}
	s.filters = nil
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.line.open {
		_, _ = fmt.Fprintln(s.err)
		s.line = marker{}
	}
	return s.writeFailed
}

type writer func([]byte) (int, error)

func (w writer) Write(p []byte) (int, error) { return w(p) }

// marker puts `| ` before each line and before each piece of a line that the terminal would break by itself.
type marker struct {
	open bool // the last line has no end yet
	col  int
}

func (m *marker) put(out *bytes.Buffer, text string, width int) {
	for _, char := range text {
		if char == '\n' && m.open {
			out.WriteByte('\n')
			m.open = false
			continue
		}
		// Every character that is not ASCII counts as two columns. So a piece is never longer than it is taken for.
		next := m.col + 1
		switch {
		case char == '\t':
			next = (m.col/8 + 1) * 8
		case char > 0x7e:
			next++
		}
		if m.open && width > 0 && next > max(width, 8) {
			out.WriteByte('\n')
			m.open = false
		}
		if !m.open {
			next += 2 - m.col
			if char == '\t' {
				next = 8
			}
			out.WriteString("| ")
			m.open = true
		}
		if char == '\n' {
			out.WriteByte('\n')
			m.open = false
			continue
		}
		out.WriteRune(char)
		m.col = next
	}
	if !m.open {
		m.col = 0
	}
}

// quoted gives a text of the run with the mark before each line.
func (s *screen) quoted(text string) string {
	var clean, out bytes.Buffer
	filter := client.NewClean(&clean)
	_, _ = io.WriteString(filter, text)
	_ = filter.Close()
	(&marker{}).put(&out, strings.TrimSuffix(clean.String(), "\n"), width(s.out))
	return out.String()
}

// lines marks what one output writes. Two outputs share one terminal, so each ends the open line of the other. It
// gets whole characters: a [client.Clean] stands before it.
type lines struct {
	s *screen
	w io.Writer
}

func (l *lines) Write(p []byte) (int, error) {
	l.s.mu.Lock()
	defer l.s.mu.Unlock()
	var out bytes.Buffer
	if l.s.line.open && l.s.owner != l && len(p) > 0 {
		out.WriteByte('\n')
		l.s.line = marker{}
	}
	l.s.owner = l
	l.s.line.put(&out, string(p), width(l.w))
	if _, err := l.w.Write(out.Bytes()); err != nil {
		return 0, err
	}
	return len(p), nil
}
