package client

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// Passing says whether an error may be over at the next try.
func Passing(err error) bool { return passing(err) }

// Close ends the connections that no call uses. The client can be used again.
func (c *Client) Close() { c.http.CloseIdleConnections() }

// RequestDigest is the digest of the request with which this client created the run. Together with the id it is what
// [Created] needs. It is empty for a run that was only read.
func (r Run) RequestDigest() string { return r.asked }

// Created is a run that this caller created before, with the digest that RequestDigest gave then. It is enough for SendSecrets.
func Created(id, requestDigest string) Run { return Run{ID: id, asked: requestDigest} }

// List reads one page of the runs, newest first. after is the next_cursor of the page before, or empty.
func (c *Client) List(ctx context.Context, after string, limit int, states []string) (page json.RawMessage, err error) {
	query := url.Values{"limit": {strconv.Itoa(limit)}}
	if after != "" {
		query.Set("cursor", after)
	}
	if len(states) > 0 {
		query.Set("state", strings.Join(states, ","))
	}
	err = c.again(ctx, func() error {
		r, err := c.request(ctx, http.MethodGet, "/runs", query, nil, "")
		if err == nil {
			page, err = c.json(r, http.StatusOK, &struct{}{})
		}
		return err
	})
	return page, err
}

// Remove removes the records and the results of a run that has ended, for good.
func (c *Client) Remove(ctx context.Context, id, reason string) (json.RawMessage, error) {
	return c.post(ctx, id, "/remove", map[string]string{"reason": reason})
}

// RemoveResults removes the results and the saved states of a run that has ended, and leaves its records and the bodies that they
// name. Only the one who created the run may, or who has the role to delete. Copies in a backup of the core stay there.
func (c *Client) RemoveResults(ctx context.Context, id string) (ResultsRemoved, error) {
	var out ResultsRemoved
	text, err := c.post(ctx, id, "/result/remove", struct{}{})
	if err == nil {
		err = json.Unmarshal(text, &out)
	}
	return out, err
}

// ResultsRemoved is the answer of [Client.RemoveResults].
type ResultsRemoved struct {
	RunID     string    `json:"id"`
	RemovedAt time.Time `json:"removed_at"`
	// By is the right: creator or deleterecords.
	By string `json:"by"`
	// Files is how many this call took away.
	Files int `json:"files"`
}

// Signal sends a signal to a program of a run. The run's own is main. It is sent once: a second one could mean more.
func (c *Client) Signal(ctx context.Context, id, exec, signal string) (json.RawMessage, error) {
	if !execForm.MatchString(exec) {
		return nil, errExec
	}
	return c.post(ctx, id, "/execs/"+exec+"/signal", map[string]string{"signal": signal})
}

// post makes a call that is not tried again, since doing it twice is not the same as once.
func (c *Client) post(ctx context.Context, id, path string, body any) (json.RawMessage, error) {
	return c.change(ctx, http.MethodPost, id, path, body)
}

// ChangeSettings changes the network rules of a run that is going: all that is named, or nothing. It gives the values in force.
func (c *Client) ChangeSettings(ctx context.Context, id string, settings map[string]json.RawMessage) (json.RawMessage, error) {
	return c.change(ctx, http.MethodPatch, id, "/settings", map[string]any{"settings": settings})
}

// Control uses a control of the agent of a run: its permission mode, its model or its effort.
func (c *Client) Control(ctx context.Context, id, control, value string) (json.RawMessage, error) {
	return c.post(ctx, id, "/controls", map[string]string{"control": control, "value": value})
}

// AccessRequests gives what the program of a run asks for and nobody has answered.
func (c *Client) AccessRequests(ctx context.Context, id string) (raw json.RawMessage, err error) {
	if !record.IsRunID(id) {
		return nil, errRun
	}
	err = c.again(ctx, func() error {
		r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/access-requests", nil, nil, "")
		if err != nil {
			return err
		}
		raw, err = c.json(r, http.StatusOK, &struct{}{})
		return err
	})
	return raw, err
}

var requestForm = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// AnswerAccess answers one of them: deny, once or session. The same answer a second time is no error.
func (c *Client) AnswerAccess(ctx context.Context, id, request, answer string) (json.RawMessage, error) {
	if !requestForm.MatchString(request) {
		return nil, errors.New("this is not the id of a question")
	}
	return c.post(ctx, id, "/access-requests/"+request+"/answer", map[string]string{"answer": answer})
}

func (c *Client) change(ctx context.Context, method, id, path string, body any) (json.RawMessage, error) {
	if !record.IsRunID(id) {
		return nil, errRun
	}
	text, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	r, err := c.request(ctx, method, "/runs/"+id+path, nil, text, "application/json")
	if err != nil {
		return nil, err
	}
	return c.json(r, http.StatusOK, &struct{}{})
}

// Event is one message of the stream of a run's log.
type Event struct {
	// Kind is record, seal, state or end.
	Kind string
	// Seq is the number of a record.
	Seq int64
	// Data is a record or a seal byte for byte as the core stored it, or the JSON of a state.
	Data []byte
}

// Events gives what is in the log after the record of that number, and then what comes, over one connection. It returns nil
// after the end. A record that is not the next one is a break. Nobody has checked the records: Verify does that.
func (c *Client) Events(ctx context.Context, id string, after int64, take func(Event) error) error {
	if !record.IsRunID(id) {
		return errRun
	}
	r, err := c.request(ctx, http.MethodGet, "/runs/"+id+"/events/follow", url.Values{"after": {strconv.FormatInt(after, 10)}}, nil, "")
	if err != nil {
		return err
	}
	r.Header.Set("Accept", "text/event-stream")
	w, err := c.send(r, http.StatusOK)
	if err != nil {
		return err
	}
	defer func() { _ = w.Body.Close() }()
	over := false
	var stop error
	err = events(w.Body, func(kind, number, data string) error {
		e := Event{Kind: kind, Data: []byte(data)}
		switch kind {
		case "record":
			if n, err := strconv.ParseInt(number, 10, 64); err != nil || n != after+1 {
				stop = io.ErrUnexpectedEOF
				return stop
			}
			after++
			e.Seq = after
		case "seal":
			raw, err := base64.StdEncoding.DecodeString(data)
			if err != nil {
				return errStream
			}
			e.Data = raw
		case "state":
		case "end":
			over = true
		default:
			return nil // what a later version adds
		}
		if stop = take(e); stop != nil {
			return stop
		}
		if over {
			return io.EOF
		}
		return nil
	})
	switch {
	case stop != nil:
		return stop
	case over:
		return nil
	case ctx.Err() != nil:
		return ctx.Err()
	case errors.Is(err, errStream):
		return err
	}
	return io.ErrUnexpectedEOF
}

var (
	execForm = regexp.MustCompile(`^[a-z0-9-]{1,64}$`)
	errExec  = errors.New("this is not the id of a program of a run")
)

// Terminal is one connection to a program of a run, both ways. Read is for one goroutine; the others may be called beside it.
type Terminal struct {
	// Attached is the first answer of the place.
	Attached Attached
	line     io.ReadWriteCloser
	quiet    *lively
	socket   *socket
	stop     func() bool
}

// Attached says what the program is and where its streams stand.
type Attached struct {
	Exec     string `json:"exec_id"`
	Terminal bool   `json:"terminal"`
	Input    bool   `json:"input"`
	Filter   bool   `json:"terminal_filter"`
	Stdin    uint64 `json:"stdin_position"`
	Stdout   uint64 `json:"stdout_position"`
	Stderr   uint64 `json:"stderr_position"`
}

// Frame is what a place says about a program.
type Frame struct {
	// Kind is output, gap, accept, end, exit or error.
	Kind string
	// Stream is 1 for the output and 2 for the error output.
	Stream int
	// At is the position of the first byte of output, or of a gap, an accept or an end.
	At uint64
	// To is the end of a gap.
	To uint64
	// Data is output, or the JSON of an exit.
	Data []byte
	// Error is that of an error. The place closes the stream afterwards, unless its code is wrong_state.
	Error *Error
}

// OpenTerminal attaches to a program: main is that of the run. The output begins at the given positions, and nothing of it
// comes before Allow.
func (c *Client) OpenTerminal(ctx context.Context, id, exec string, stdout, stderr uint64) (*Terminal, error) {
	path := "/runs/" + id + "/terminal"
	switch {
	case !record.IsRunID(id):
		return nil, errRun
	case !execForm.MatchString(exec):
		return nil, errExec
	case exec != "main":
		path = "/runs/" + id + "/execs/" + exec + "/stream"
	}
	line, err := c.open(ctx, path, url.Values{"stdout_position": {strconv.FormatUint(stdout, 10)}, "stderr_position": {strconv.FormatUint(stderr, 10)}})
	if err != nil {
		return nil, err
	}
	quiet := newLively(line)
	t := &Terminal{line: line, quiet: quiet, socket: &socket{r: bufio.NewReader(quiet), w: line, limit: mostWrite, giveUp: func() { _ = line.Close() }}}
	t.stop = context.AfterFunc(ctx, func() { _ = line.Close() })
	first, err := t.socket.read()
	if err == nil && (len(first) == 0 || first[0] != 0x81 || json.Unmarshal(first[1:], &t.Attached) != nil) {
		err = errFrame
	}
	if err != nil {
		t.Close()
		return nil, err
	}
	return t, nil
}

// mostWrite is how long a place may take to read a frame, also the answer to a ping. Then the connection is given up.
const mostWrite = 30 * time.Second

// Limit changes that time. Call it before anything else.
func (t *Terminal) Limit(d time.Duration) { t.socket.limit = d }

// Close leaves the program alone: it goes on.
func (t *Terminal) Close() {
	t.stop()
	t.quiet.timer.Stop()
	_ = t.line.Close()
}

// Read gives the next frame. A connection that ends before exit is a break.
func (t *Terminal) Read() (Frame, error) {
	for {
		message, err := t.socket.read()
		if err != nil {
			return Frame{}, err
		}
		if len(message) == 0 {
			return Frame{}, errFrame
		}
		kind, rest := message[0], message[1:]
		number := func(i int) uint64 { return binary.BigEndian.Uint64(rest[i:]) }
		switch kind {
		case 0x81:
			return Frame{}, errFrame
		case 0x82, 0x83:
			if len(rest) < 9 {
				return Frame{}, errFrame
			}
			return Frame{Kind: "output", Stream: int(kind - 0x81), At: number(0), Data: rest[8:]}, nil
		case 0x84:
			if len(rest) != 17 || rest[0] != 1 && rest[0] != 2 || number(9) <= number(1) {
				return Frame{}, errFrame
			}
			return Frame{Kind: "gap", Stream: int(rest[0]), At: number(1), To: number(9)}, nil
		case 0x85:
			if len(rest) != 8 {
				return Frame{}, errFrame
			}
			return Frame{Kind: "accept", At: number(0)}, nil
		case 0x86:
			if len(rest) != 9 || rest[0] != 1 && rest[0] != 2 {
				return Frame{}, errFrame
			}
			return Frame{Kind: "end", Stream: int(rest[0]), At: number(1)}, nil
		case 0x87:
			if !json.Valid(rest) {
				return Frame{}, errFrame
			}
			return Frame{Kind: "exit", Data: rest}, nil
		case 0x88:
			var form struct {
				Error Error `json:"error"`
			}
			if json.Unmarshal(rest, &form) != nil {
				return Frame{}, errFrame
			}
			if form.Error.Code == "unavailable" || form.Error.Code == "log_unavailable" {
				form.Error.Status = http.StatusServiceUnavailable
			}
			return Frame{Kind: "error", Error: &form.Error}, nil
		}
		// What a later version adds.
	}
}

// Allow lets the place send the output of a stream up to a position. A lower one than before is a fault.
func (t *Terminal) Allow(stream int, to uint64) error {
	return t.socket.write(0x2, binary.BigEndian.AppendUint64([]byte{frameAllow, byte(stream)}, to)) //nolint:gosec // 1 or 2
}

// mostTyped is how much one frame of input has.
const mostTyped = 32 << 10

// Type sends input that begins at a position.
func (t *Terminal) Type(at uint64, data []byte) error {
	for len(data) > 0 {
		n := min(len(data), mostTyped)
		if err := t.socket.write(0x2, append(binary.BigEndian.AppendUint64([]byte{0x01}, at), data[:n]...)); err != nil {
			return err
		}
		at, data = at+uint64(n), data[n:] //nolint:gosec // small
	}
	return nil
}

// TypeEnd ends the input. A terminal has no end of its input; there, type the byte 0x04.
func (t *Terminal) TypeEnd(at uint64) error {
	return t.socket.write(0x2, binary.BigEndian.AppendUint64([]byte{0x02}, at))
}

// Resize gives the terminal a size.
func (t *Terminal) Resize(columns, rows uint16) error {
	return t.socket.write(0x2, binary.BigEndian.AppendUint16(binary.BigEndian.AppendUint16([]byte{0x03}, columns), rows))
}
