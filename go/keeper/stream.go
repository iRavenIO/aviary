package keeper

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// The frames of api/run/v1/streams.md, section 1.
const (
	inInput, inEnd, inResize, inAllow = 0x01, 0x02, 0x03, 0x04

	outAttached, outOutput, outError, outGap  = 0x81, 0x82, 0x83, 0x84
	outAccept, outEnd, outExit, outErrorFrame = 0x85, 0x86, 0x87, 0x88
)

const (
	ahead    = 256 << 10 // bytes of input that a client may send beyond the last accept
	oneFrame = 32 << 10  // of output
	// After quiet without a byte of the client the server asks, and after answerWait more it closes.
	quiet      = 60 * time.Second
	answerWait = 30 * time.Second
)

// viewer is one client at one program. One goroutine reads what he sends, one gives his input to the program, and one,
// the caller of show, writes all that he gets.
type viewer struct {
	calls *calls
	l     *live
	ws    *socket
	heard atomic.Int64 // when the last byte came

	mu     sync.Mutex
	wake   chan struct{} // has one for the writer when something below changed
	work   chan struct{} // the same for pump
	allow  [3]int64
	next   int64 // the position of his next input
	begun  bool  // he has sent input
	queue  []piece
	queued int64
	given  int64 // up to where his input is with the program
	pongs  [][]byte
	refuse error // what he hears of, and the stream goes on
	told   bool
	fault  error // ends the stream
	gone   bool
}

type piece struct {
	b    []byte
	last bool
}

func (v *viewer) change(f func()) {
	v.mu.Lock()
	defer v.mu.Unlock()
	f()
	for _, c := range []chan struct{}{v.wake, v.work} {
		select {
		case c <- struct{}{}:
		default:
		}
	}
}

// stream shows a program to a client and gives it what he types, until one of them is over.
func (c *calls) stream(w http.ResponseWriter, r *http.Request, by run.Actor, l *live) error {
	accept, err := opening(r, subprotocol)
	if err != nil {
		return err
	}
	var at [3]int64
	l.mu.Lock()
	outs := []int{1, 2}
	if l.terminal {
		outs = outs[:1]
	}
	for i, name := range map[int]string{1: "stdout_position", 2: "stderr_position"} {
		if at[i], err = position(r, name); err != nil {
			break
		}
		if size := l.out[i].to; at[i] > size {
			err = &run.Error{Code: run.PositionOutOfRange, Message: "The output is not that long.", Details: map[string]any{"bytes": size}}
			break
		}
	}
	// Who started an exec and comes to it first is in its record already. Nobody has joined the run's own program.
	first := !l.attached && by == l.owner && l != c.main
	l.mu.Unlock()
	if err != nil {
		return err
	}
	c.mu.Lock()
	if c.over || c.open >= mostStreams {
		c.mu.Unlock()
		return &run.Error{Code: run.LimitReached, Message: "The run has all the streams that it may have at one time.", Details: map[string]any{"limit": "streams_per_run"}}
	}
	c.open++
	c.streams.Add(1)
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		c.open--
		c.mu.Unlock()
		c.streams.Done()
	}()
	defer c.k.driver.Hold()()
	if !first {
		act, word := "exec", "Exec"
		if l.exec().Kind == run.KindShell {
			act, word = "shell", "Shell"
		}
		joined := run.Record{
			Time: time.Now(), Kind: "process", Outcome: outcomeOK, Summary: word + " joined", Actor: &by,
			Attrs: map[string]any{"act": act, "step": "joined", "id": l.id()},
		}
		if l == c.main {
			if err := c.joinMain(r.Context(), joined); err != nil {
				return err
			}
		} else if c.k.store.Record(r.Context(), joined) != nil {
			return errNotRecorded
		}
	}
	ws, err := upgrade(w, accept, subprotocol)
	if err != nil {
		return nil //nolint:nilerr // the connection is gone, and nobody hears an answer
	}
	defer func() { _ = ws.conn.Close() }()
	v := &viewer{calls: c, l: l, ws: ws, wake: make(chan struct{}, 1), work: make(chan struct{}, 1)}
	v.heard.Store(time.Now().UnixNano())
	early, _ := ws.in.Peek(ws.in.Buffered()) // what the server read before the upgrade
	ws.in = bufio.NewReader(heard{io.MultiReader(bytes.NewReader(slices.Clone(early)), ws.conn), &v.heard})
	v.show(at, outs)
	return nil
}

// heard notes each time in which bytes came.
type heard struct {
	from io.Reader
	at   *atomic.Int64
}

func (h heard) Read(b []byte) (int, error) {
	n, err := h.from.Read(b)
	if n > 0 {
		h.at.Store(time.Now().UnixNano())
	}
	return n, err
}

// show writes everything that the client gets, and returns when the stream is over.
func (v *viewer) show(at [3]int64, outs []int) {
	l := v.l
	l.mu.Lock()
	l.attached = true
	from := at
	hello := map[string]any{"exec_id": l.about.ID, "terminal": l.terminal, "input": l.takes, "terminal_filter": true, "stdin_position": l.given}
	v.next, v.given = l.given, l.given
	said := l.given
	for _, i := range outs {
		from[i] = max(at[i], l.out[i].from)
		hello[[]string{"", "stdout_position", "stderr_position"}[i]] = from[i]
	}
	l.mu.Unlock()
	if v.json(outAttached, hello) != nil {
		return
	}
	for _, i := range outs {
		if at[i] >= 0 && from[i] > at[i] && v.gap(i, at[i], from[i]) != nil {
			return
		}
	}
	ctx, stop := context.WithCancel(v.calls.ctx)
	defer stop()
	go v.read()
	go v.pump(ctx)

	var ended [3]bool
	pinged := time.Time{}
	look := time.NewTicker(quiet / 12)
	defer look.Stop()
	for {
		l.mu.Lock()
		changed, done, about := l.changed, l.done, l.about
		l.mu.Unlock()
		v.mu.Lock()
		allow, given, pongs, refuse, fault, gone := v.allow, v.given, v.pongs, v.refuse, v.fault, v.gone
		v.pongs, v.refuse = nil, nil
		v.mu.Unlock()
		switch {
		case fault != nil:
			_ = v.error(fault)
			v.ws.close(closeProtocol, "")
			return
		case gone:
			v.ws.close(closeNormal, "")
			return
		}
		for _, p := range pongs {
			if v.ws.write(wsPong, p) != nil {
				return
			}
		}
		if refuse != nil && v.error(refuse) != nil {
			return
		}
		if given > said {
			said = given
			if v.frame(outAccept, binary.BigEndian.AppendUint64(nil, uint64(said))) != nil { //nolint:gosec // a count
				return
			}
		}
		moved := false
		for _, i := range outs {
			if ended[i] {
				continue
			}
			l.mu.Lock()
			t := &l.out[i]
			kept, to := t.from, t.to
			var b []byte
			if begin := max(from[i], kept); begin < min(to, allow[i]) {
				b = slices.Clone(t.b[begin-kept : min(to, allow[i], begin+oneFrame)-kept])
			}
			l.mu.Unlock()
			var err error
			if from[i] < kept && allow[i] > from[i] {
				err, from[i] = v.gap(i, from[i], kept), kept
			}
			if err == nil && len(b) > 0 {
				err = v.frame(byte(outOutput+i-1), append(binary.BigEndian.AppendUint64(nil, uint64(from[i])), b...)) //nolint:gosec // a count
				from[i], moved = from[i]+int64(len(b)), true
			}
			if err == nil && done && from[i] == to {
				ended[i], moved = true, true
				err = v.frame(outEnd, binary.BigEndian.AppendUint64([]byte{byte(i)}, uint64(to))) //nolint:gosec // a count
			}
			if err != nil {
				return
			}
		}
		if done && !slices.ContainsFunc(outs, func(i int) bool { return !ended[i] }) {
			if v.json(outExit, about.End) == nil {
				v.ws.close(closeNormal, "")
			}
			return
		}
		if moved {
			continue
		}
		select {
		case <-changed:
		case <-v.wake:
		case <-ctx.Done():
			_ = v.error(&run.Error{Code: run.Unavailable, Message: "The keeper of the run ends."})
			v.ws.close(closeAgain, "")
			return
		case <-look.C:
			last := time.Unix(0, v.heard.Load())
			switch {
			case time.Since(last) < quiet:
				pinged = time.Time{}
			case pinged.IsZero():
				pinged = time.Now()
				if v.ws.write(wsPing, nil) != nil {
					return
				}
			case time.Since(pinged) > answerWait:
				return
			}
		}
	}
}

func (v *viewer) frame(kind byte, b []byte) error {
	return v.ws.write(wsBinary, append([]byte{kind}, b...))
}

func (v *viewer) json(kind byte, about any) error {
	b, err := json.Marshal(about)
	if err != nil {
		return err
	}
	return v.frame(kind, b)
}

func (v *viewer) gap(i int, from, to int64) error {
	b := binary.BigEndian.AppendUint64([]byte{byte(i)}, uint64(from))    //nolint:gosec // 1 or 2, and a count
	return v.frame(outGap, binary.BigEndian.AppendUint64(b, uint64(to))) //nolint:gosec // a count
}

func (v *viewer) error(why error) error {
	_, about := errorAnswer(why, "stream")
	return v.json(outErrorFrame, about)
}

// read takes what the client sends until he is gone or breaks the rules.
func (v *viewer) read() {
	for {
		kind, b, err := v.ws.read()
		switch {
		case errors.Is(err, errFrame):
		case err != nil, kind == wsClose:
			v.change(func() { v.gone = true })
			return
		case kind == wsPing:
			v.change(func() {
				if len(v.pongs) < 4 { // one answer may stand for several
					v.pongs = append(v.pongs, b)
				}
			})
			continue
		case kind == wsPong:
			continue
		default:
			err = v.take(b)
		}
		if err != nil {
			v.change(func() { v.fault = bad("A frame of the stream breaks the contract.") })
			return
		}
	}
}

func (v *viewer) take(b []byte) error {
	if len(b) == 0 {
		return errFrame
	}
	kind, b := b[0], b[1:]
	number := func() int64 { return int64(min(binary.BigEndian.Uint64(b), 1<<62)) } //nolint:gosec // it fits
	switch {
	case kind == inInput && len(b) > 8, kind == inEnd && len(b) == 8 && !v.l.terminal:
		at := number()
		var err error
		v.change(func() {
			if !v.l.takes {
				v.say()
				return
			}
			if !v.begun && at >= v.next {
				v.next, v.given, v.begun = at, at, true
			}
			n := int64(len(b) - 8)
			if at != v.next || v.queued+n > ahead {
				err = errFrame
				return
			}
			v.begun = true
			v.next, v.queued = v.next+n, v.queued+n
			v.queue = append(v.queue, piece{b[8:], kind == inEnd})
		})
		return err
	case kind == inResize && len(b) == 4 && v.l.terminal:
		size := link.Size{Columns: binary.BigEndian.Uint16(b), Rows: binary.BigEndian.Uint16(b[2:])}
		if size.Columns < 1 || size.Columns > 1000 || size.Rows < 1 || size.Rows > 1000 {
			return errFrame
		}
		if v.l == v.calls.main { // it can come before the program
			v.calls.k.machine.resize(size)
		} else if r, _ := v.calls.k.driver.Run(); r.State == run.Running && !v.l.over() {
			_ = v.calls.k.machine.send(link.Resize{ID: v.l.id(), Size: size})
		}
		return nil
	case kind == inAllow && len(b) == 9 && (b[0] == 1 || b[0] == 2 && !v.l.terminal):
		i := b[0]
		b = b[1:]
		to, err := number(), error(nil)
		v.change(func() {
			if to < v.allow[i] {
				err = errFrame
			}
			v.allow[i] = to
		})
		return err
	}
	return errFrame
}

// say tells the client once that his input goes nowhere. It runs under v.mu.
func (v *viewer) say() {
	if !v.told {
		v.told, v.refuse = true, wrongState("closed", "The program takes no input.")
	}
}

// pump gives the input of the client to the program, in order.
func (v *viewer) pump(ctx context.Context) {
	for {
		v.mu.Lock()
		var p piece
		there := len(v.queue) > 0
		if there {
			p = v.queue[0]
		}
		v.mu.Unlock()
		if !there {
			select {
			case <-v.work:
				continue
			case <-ctx.Done():
				return
			}
		}
		err := v.l.give(ctx, p.b, p.last)
		if ctx.Err() != nil {
			return
		}
		v.change(func() {
			v.queue, v.queued = v.queue[1:], v.queued-int64(len(p.b))
			if err != nil {
				v.say()
				return
			}
			v.given += int64(len(p.b))
		})
	}
}
