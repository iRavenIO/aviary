package stand

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// Live is what a place shows of a run beside [Place]: its log, and a program that repeats what is typed. Set it before
// the first call.
type Live struct {
	// Records are the lines of the log. A connection ends after CutRecords of them, so a client has to ask again.
	Records []string
	// Seal changes the seal over the last record. Nil leaves it.
	Seal       func(*record.Seal)
	CutRecords int
	// Echo makes the terminal give back what is typed. A connection ends after CutTyped bytes of input, of which the
	// program got LoseTyped fewer.
	Echo                bool
	CutTyped, LoseTyped int
	// Held is a relay that keeps the bytes that got lost, and delivers them after the next connection was made.
	Held bool
	held []byte
	// Deaf, if there is one, is a terminal that reads nothing until it is closed.
	Deaf chan struct{}
	// Gaps is how many gaps it sends first, each this many bytes long, whatever the client allowed.
	Gaps, Gap int
	// States and Seals are how often a log says the same again. LoseSeal ends the first connection before the seal, and a
	// later one gives it only to a client that asks from before the last record.
	States, Seals int
	LoseSeal      bool
	// Flood makes it send this many bytes at once, whatever the client allowed.
	Flood int

	mu      sync.Mutex
	asked   []int
	heard   []string
	typed   []byte
	out     []byte
	cuts    int
	changed chan struct{}
	allowed int
}

// Allowed gives how much output the client allowed so far.
func (l *Live) Allowed() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.allowed
}

// Asked gives the numbers after which clients asked for the log.
func (l *Live) Asked() []int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.Clone(l.asked)
}

// Heard gives the resizes, the ends of input, the signals and the reasons that arrived, in order.
func (l *Live) Heard() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return slices.Clone(l.heard)
}

// Typed gives the input that the program got.
func (l *Live) Typed() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return string(l.typed)
}

func (l *Live) note(text string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.heard = append(l.heard, text)
}

func (p *Place) say(w http.ResponseWriter, r *http.Request, answer string) {
	body, _ := io.ReadAll(r.Body)
	p.Live.note(r.URL.Path + " " + string(body))
	_, _ = io.WriteString(w, answer)
}

// log sends the records after the one that the client names, then the end.
func (p *Place) log(w http.ResponseWriter, r *http.Request) {
	l := &p.Live
	after, _ := strconv.Atoi(r.URL.Query().Get("after"))
	l.mu.Lock()
	l.asked = append(l.asked, after)
	first := len(l.asked) == 1
	l.mu.Unlock()
	w.Header().Set("Content-Type", "text/event-stream")
	for range 1 + l.States {
		if _, err := fmt.Fprint(w, "event: state\ndata: {\"state\":\"running\",\"since\":\"x\"}\n\n"); err != nil {
			return
		}
	}
	flow := http.NewResponseController(w)
	for i := after; i < len(l.Records); i++ {
		if l.CutRecords > 0 && i-after >= l.CutRecords {
			return
		}
		if _, err := fmt.Fprintf(w, "id: %d\nevent: record\ndata: %s\n\n", i+1, l.Records[i]); err != nil {
			return
		}
		_ = flow.Flush()
	}
	seal := record.Seal{DeviceID: Device, Scope: record.ScopeRun, RunID: Run, Seq: int64(len(l.Records)), Ts: 1, Policy: record.PolicyHybrid,
		Head: record.HashOf([]byte(l.Records[len(l.Records)-1]))}
	if l.Seal != nil {
		l.Seal(&seal)
	}
	signed, err := seal.Sign(p.Core.Signers...)
	if err != nil {
		p.t.Error(err)
	}
	if l.LoseSeal && first {
		return
	}
	for range 1 + l.Seals {
		if l.LoseSeal && after >= len(l.Records) {
			break
		}
		if _, err := fmt.Fprintf(w, "event: seal\ndata: %s\n\n", base64.StdEncoding.EncodeToString(signed)); err != nil {
			return
		}
	}
	_, _ = fmt.Fprint(w, "event: end\ndata: {}\n\n")
}

// Device is the sender of the log.
const Device = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"

// Chain makes the lines of a log with one record for each text.
func Chain(texts ...string) (lines []string) {
	link := ""
	for i, text := range texts {
		body := map[string]any{"schema": record.Schema, "run_id": Run, "device_id": Device, "seq": i + 1, "summary": text}
		if link != "" {
			body["prev_hash"] = link
		}
		raw, _ := json.Marshal(body)
		value, _ := record.ParsePlain(raw, 1<<20)
		line, _ := value.Canonical()
		lines, link = append(lines, string(line)), record.HashOf(line).String()
	}
	return lines
}

// echo is a terminal whose program repeats its input. The byte 0x04 ends it.
func (p *Place) echo(line net.Conn, from io.Reader, at int) {
	l := &p.Live
	l.mu.Lock()
	if l.changed == nil {
		l.changed = make(chan struct{})
	}
	begin, next := len(l.typed), len(l.typed)
	l.mu.Unlock()
	Frame(line, 0x81, fmt.Appendf(nil, `{"exec_id":"main","terminal":true,"input":true,"terminal_filter":true,"stdin_position":%d,"stdout_position":%d}`, begin, at))
	if l.Deaf != nil {
		// Each ping wants an answer that nobody reads, so what the system keeps for the connection is soon full.
		go func() {
			for range 40_000 {
				_, _ = line.Write(append([]byte{0x89, 125}, make([]byte, 125)...))
			}
		}()
		<-l.Deaf
		return
	}
	frames, gone := make(chan []byte), make(chan struct{})
	defer close(gone)
	go func() {
		defer close(frames)
		for {
			b, err := clientFrame(from)
			if err != nil {
				return
			}
			select {
			case frames <- b:
			case <-gone:
				return
			}
		}
	}()
	allowed := 0
	for range l.Gaps {
		Frame(line, 0x84, number(number([]byte{1}, at), at+l.Gap))
		at += l.Gap
	}
	if l.Gaps > 0 {
		l.mu.Lock()
		l.out = make([]byte, at) // the program wrote it, and it is gone
		l.mu.Unlock()
	}
	for sent := 0; sent < l.Flood; sent += 60_000 {
		Frame(line, 0x82, append(number(nil, at+sent), make([]byte, 60_000)...))
	}
	for {
		l.mu.Lock()
		end := min(len(l.out), allowed, at+p.Piece)
		var piece []byte
		if end > at {
			piece = slices.Clone(l.out[at:end])
		}
		over, changed := len(l.typed) > 0 && l.typed[len(l.typed)-1] == 4 && at+len(piece) == len(l.out), l.changed
		l.mu.Unlock()
		if piece != nil {
			Frame(line, 0x82, append(number(nil, at), piece...))
			at = end
			continue
		}
		if over {
			Frame(line, 0x86, number([]byte{1}, at))
			Frame(line, 0x87, []byte(`{"reason":"exited","exit_status":0}`))
			p.End()
			// A close with bytes still unread resets the connection on Linux, and the exit is then lost: the client
			// closes first.
			_ = line.SetReadDeadline(time.Now().Add(5 * time.Second))
			for range frames {
			}
			return
		}
		select {
		case b, more := <-frames:
			if !more {
				return
			}
			switch b[0] {
			case 0x01:
				if int(binary.BigEndian.Uint64(b[1:])) != next { //nolint:gosec // small
					Frame(line, 0x88, []byte(`{"error":{"code":"invalid_request","message":"Another position."}}`))
					return
				}
				data := b[9:]
				l.mu.Lock()
				cut := l.CutTyped > 0 && l.cuts == 0
				if cut {
					l.cuts++
					arrived := max(0, min(l.CutTyped, len(data))-l.LoseTyped)
					if l.Held {
						l.held = slices.Clone(data[arrived:])
					}
					data = data[:arrived]
				} else if l.held != nil {
					l.typed, l.out, l.held = append(l.typed, l.held...), append(l.out, l.held...), nil
				}
				l.typed, l.out = append(l.typed, data...), append(l.out, data...)
				close(l.changed)
				l.changed = make(chan struct{})
				l.mu.Unlock()
				if cut {
					return
				}
				next += len(data)
				Frame(line, 0x85, number(nil, next))
			case 0x03:
				l.note(fmt.Sprintf("size %dx%d", binary.BigEndian.Uint16(b[1:]), binary.BigEndian.Uint16(b[3:])))
			case 0x04:
				allowed = int(binary.BigEndian.Uint64(b[2:])) //nolint:gosec // small
				l.mu.Lock()
				l.allowed = allowed
				l.mu.Unlock()
			}
		case <-changed:
		case <-time.After(time.Minute):
			return
		}
	}
}

// clientFrame reads one whole message of a client.
func clientFrame(from io.Reader) ([]byte, error) {
	for {
		head := make([]byte, 2)
		if _, err := io.ReadFull(from, head); err != nil {
			return nil, err
		}
		size := int(head[1] & 0x7f)
		if size == 126 {
			long := make([]byte, 2)
			if _, err := io.ReadFull(from, long); err != nil {
				return nil, err
			}
			size = int(binary.BigEndian.Uint16(long))
		}
		data := make([]byte, 4+size)
		if _, err := io.ReadFull(from, data); err != nil {
			return nil, err
		}
		for i := range size {
			data[4+i] ^= data[i%4]
		}
		if head[0] == 0x82 && size > 0 {
			return data[4:], nil
		}
	}
}
