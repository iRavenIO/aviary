package live

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

const (
	// mostMessage bounds one message, and listPart is how many things one message of a list names.
	mostMessage = 8 << 20
	listPart    = 2_000
	pieceSize   = 128 << 10
	// taken back: the content ends here and is not whole.
	broken = ^uint32(0)
)

// The questions of the Mac.
const (
	doLook    = "look"
	doGet     = "get"
	doPut     = "put"
	doDelete  = "delete"
	doMembers = "members"
	doMember  = "member"
	doGit     = "git"
	doReady   = "ready"
	doDone    = "done"
)

// question is what the Mac asks. The content of a file follows a put.
type question struct {
	Do string `json:"do"`
	// Exclude is in the first one: the names that the run keeps for itself.
	Exclude []string `json:"exclude,omitempty"`
	Entry   *Entry   `json:"entry,omitempty"`
	Was     *Entry   `json:"was,omitempty"`
	Member  *Member  `json:"member,omitempty"`
	Count   int      `json:"count,omitempty"` // of the members that follow in parts
	Config  string   `json:"config,omitempty"`
}

// answer is what the side of the run says. Parts of a list come first, each with More.
type answer struct {
	More    bool              `json:"more,omitempty"`
	Entries []Entry           `json:"entries,omitempty"`
	Gone    []string          `json:"gone,omitempty"`
	Unclear map[string]string `json:"unclear,omitempty"`
	Closed  []string          `json:"closed,omitempty"`
	Members []Member          `json:"members,omitempty"`
	// Ending: the program of the run has ended, and the run waits for the last changes to be taken.
	Ending bool   `json:"ending,omitempty"`
	Code   string `json:"code,omitempty"`
	Text   string `json:"text,omitempty"`
}

func answerOf(err error) answer {
	if err == nil {
		return answer{}
	}
	text := err.Error()
	return answer{Code: codeOf(err), Text: text[:min(len(text), 500)]}
}

func (a answer) err() error {
	if a.Code == "" {
		return nil
	}
	return &Refused{Code: a.Code, Text: a.Text}
}

// wire is one end of the stream.
type wire struct {
	r *bufio.Reader
	w *bufio.Writer
}

func newWire(c io.ReadWriter) *wire {
	return &wire{r: bufio.NewReaderSize(c, pieceSize), w: bufio.NewWriterSize(c, pieceSize)}
}

func (w *wire) say(m any) error {
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	if len(b) > mostMessage {
		return errors.New("live: a message is too long")
	}
	if err := binary.Write(w.w, binary.BigEndian, uint32(len(b))); err != nil { //nolint:gosec // it is bounded above
		return err
	}
	_, err = w.w.Write(b)
	return err
}

func (w *wire) hear(m any) error {
	var size uint32
	if err := binary.Read(w.r, binary.BigEndian, &size); err != nil {
		return err
	}
	if size > mostMessage {
		return errors.New("live: a message is too long")
	}
	b := make([]byte, size)
	if _, err := io.ReadFull(w.r, b); err != nil {
		return noEnd(err)
	}
	if err := json.Unmarshal(b, m); err != nil {
		return fmt.Errorf("live: a message cannot be read: %w", err)
	}
	return nil
}

func noEnd(err error) error {
	if err == io.EOF {
		return io.ErrUnexpectedEOF
	}
	return err
}

// send writes the content in pieces. A content that breaks off is taken back, and the stream goes on.
func (w *wire) send(content io.Reader) error {
	piece := make([]byte, pieceSize)
	for {
		n, err := io.ReadFull(content, piece)
		last := err == io.EOF || err == io.ErrUnexpectedEOF
		if err != nil && !last {
			return binary.Write(w.w, binary.BigEndian, broken)
		}
		if n > 0 {
			if err := binary.Write(w.w, binary.BigEndian, uint32(n)); err != nil { //nolint:gosec // at most pieceSize
				return err
			}
			if _, err := w.w.Write(piece[:n]); err != nil {
				return err
			}
		}
		if last {
			return binary.Write(w.w, binary.BigEndian, uint32(0))
		}
	}
}

// pieces reads a content that comes in pieces.
type pieces struct {
	w    *wire
	room int64 // the most that may come
	left uint32
	end  error
	// lost is an error of the stream itself.
	lost error
}

func (p *pieces) Read(b []byte) (int, error) {
	if p.end != nil {
		return 0, p.end
	}
	if p.left == 0 {
		if err := binary.Read(p.w.r, binary.BigEndian, &p.left); err != nil {
			return p.fail(err)
		}
		switch {
		case p.left == 0:
			p.end = io.EOF
			return 0, io.EOF
		case p.left == broken:
			p.left = 0
			p.end = refuse(Changed, "it is another file by now")
			return 0, p.end
		case p.left > pieceSize, int64(p.left) > p.room:
			return p.fail(errors.New("live: a content is longer than it was named"))
		}
		p.room -= int64(p.left)
	}
	n, err := p.w.r.Read(b[:min(len(b), int(p.left))])
	p.left -= uint32(n) //nolint:gosec // n is at most left
	if err != nil {
		return p.fail(err)
	}
	return n, nil
}

func (p *pieces) fail(err error) (int, error) {
	p.end, p.lost = noEnd(err), noEnd(err)
	return 0, p.end
}

// Close reads what is left, so that the next message follows. Its error is one of the stream.
func (p *pieces) Close() error {
	_, _ = io.Copy(io.Discard, p)
	return p.lost
}
