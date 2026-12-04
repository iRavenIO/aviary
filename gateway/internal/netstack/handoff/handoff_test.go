package handoff

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"sync"
	"syscall"
	"testing"
	"time"
)

func pair(t *testing.T, kind int) (*net.UnixConn, *net.UnixConn) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, kind, 0)
	if err != nil {
		t.Fatal(err)
	}
	out := make([]*net.UnixConn, 2)
	for i, fd := range fds {
		f := os.NewFile(uintptr(fd), "pair")
		c, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		out[i] = c.(*net.UnixConn)
	}
	t.Cleanup(func() { _ = out[0].Close(); _ = out[1].Close() })
	return out[0], out[1]
}

var good = Header{ID: 7, Name: "api.example.com", Addr: netip.MustParseAddr("198.18.0.1"), Port: 443}

func TestHeaderRoundTrip(t *testing.T) {
	for _, h := range []Header{good, {ID: maxID, Addr: netip.MustParseAddr("203.0.113.10"), Port: 80}} {
		b, err := h.Marshal()
		if err != nil {
			t.Fatal(err)
		}
		got, err := Unmarshal(b)
		if err != nil || got != h {
			t.Fatalf("round trip: %+v, %v", got, err)
		}
	}
}

func TestHeaderRefusesBadFields(t *testing.T) {
	v6 := netip.MustParseAddr("::1")
	for name, h := range map[string]Header{
		"zero id":      {ID: 0, Addr: good.Addr, Port: 1},
		"id too large": {ID: maxID + 1, Addr: good.Addr, Port: 1},
		"no address":   {ID: 1, Port: 1},
		"IPv6":         {ID: 1, Addr: v6, Port: 1},
		"port zero":    {ID: 1, Addr: good.Addr},
		"upper case":   {ID: 1, Addr: good.Addr, Port: 1, Name: "Example.com"},
		"trailing dot": {ID: 1, Addr: good.Addr, Port: 1, Name: "example.com."},
		"address name": {ID: 1, Addr: good.Addr, Port: 1, Name: "127.0.0.1"},
		"numeric":      {ID: 1, Addr: good.Addr, Port: 1, Name: "example.0x7f"},
		"wildcard":     {ID: 1, Addr: good.Addr, Port: 1, Name: "*.example.com"},
		"localhost":    {ID: 1, Addr: good.Addr, Port: 1, Name: "localhost"},
		"under it":     {ID: 1, Addr: good.Addr, Port: 1, Name: "a.localhost"},
		"control":      {ID: 1, Addr: good.Addr, Port: 1, Name: "a\nb.com"},
	} {
		if _, err := h.Marshal(); !errors.Is(err, ErrHeader) {
			t.Errorf("%s: marshal gave %v", name, err)
		}
	}
}

func TestUnmarshalRefusesBadBytes(t *testing.T) {
	b, _ := good.Marshal()
	mut := func(f func([]byte) []byte) []byte { return f(append([]byte(nil), b...)) }
	for name, raw := range map[string][]byte{
		"empty":         nil,
		"short":         b[:fixedBytes-1],
		"magic":         mut(func(c []byte) []byte { c[0] = 'X'; return c }),
		"version":       mut(func(c []byte) []byte { c[4] = 2; return c }),
		"trailing byte": append(append([]byte(nil), b...), 'x'),
		"length short":  mut(func(c []byte) []byte { c[fixedBytes-1]++; return c }),
		"length long":   mut(func(c []byte) []byte { c[fixedBytes-1]--; return c }),
		"too long":      make([]byte, MaxHeaderBytes+1),
	} {
		if _, err := Unmarshal(raw); !errors.Is(err, ErrHeader) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestSendAndReceiveAStream(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	var wg sync.WaitGroup
	const streams = 8
	locals := make([]net.Conn, streams)
	for i := 0; i < streams; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			h := good
			h.ID = uint64(i + 1)
			c, err := s.Open(h)
			if err != nil {
				t.Error(err)
				return
			}
			locals[i] = c
		}(i)
	}
	seen := map[uint64]*os.File{}
	for i := 0; i < streams; i++ {
		h, f, err := Receive(px)
		if err != nil {
			t.Fatal(err)
		}
		if h.Name != good.Name || h.Addr != good.Addr || h.Port != good.Port {
			t.Fatalf("header %+v", h)
		}
		seen[h.ID] = f
	}
	wg.Wait()
	for i, c := range locals {
		f := seen[uint64(i+1)]
		if c == nil || f == nil {
			t.Fatalf("stream %d missing", i+1)
		}
		remote, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		if _, err := c.Write([]byte("ping")); err != nil {
			t.Fatal(err)
		}
		buf := make([]byte, 4)
		_ = remote.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.ReadFull(remote, buf); err != nil || string(buf) != "ping" {
			t.Fatalf("stream %d carried %q, %v", i+1, buf, err)
		}
		_ = c.Close()
		_ = remote.Close()
	}
	_ = ns.Close()
	if _, _, err := Receive(px); !errors.Is(err, io.EOF) {
		t.Fatalf("after the channel closed: %v, want EOF", err)
	}
}

// raw sends one message with the given length prefix, body and descriptors.
func raw(t *testing.T, c *net.UnixConn, length int, body []byte, fds ...int) {
	t.Helper()
	msg := binary.BigEndian.AppendUint16(nil, uint16(length))
	msg = append(msg, body...)
	var oob []byte
	if len(fds) > 0 {
		oob = syscall.UnixRights(fds...)
	}
	if _, _, err := c.WriteMsgUnix(msg, oob, nil); err != nil {
		t.Fatal(err)
	}
}

func streamFD(t *testing.T) int {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Close(fds[0]); _ = syscall.Close(fds[1]) })
	return fds[0]
}

func openFDs(t *testing.T) int {
	t.Helper()
	entries, err := os.ReadDir("/dev/fd")
	if err != nil {
		t.Fatal(err)
	}
	return len(entries)
}

// TestReceiveRefusesBadMessages: the av-proxy side refuses every message
// that is not one valid header with exactly one stream socket, and leaks no
// descriptor that came with a refused message.
func TestReceiveRefusesBadMessages(t *testing.T) {
	b, _ := good.Marshal()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = r.Close(); _ = w.Close() }()
	cases := []struct {
		name   string
		length int
		body   []byte
		fds    func() []int
		want   error
	}{
		{"no descriptor", len(b), b, func() []int { return nil }, ErrDescriptor},
		{"two descriptors", len(b), b, func() []int { return []int{streamFD(t), streamFD(t)} }, ErrDescriptor},
		{"a pipe, not a socket", len(b), b, func() []int { return []int{int(r.Fd())} }, ErrDescriptor},
		{"bad header", len(b), append([]byte("XXXX"), b[4:]...), func() []int { return []int{streamFD(t)} }, ErrHeader},
		{"zero length", 0, nil, func() []int { return []int{streamFD(t)} }, ErrHeader},
		{"length too large", MaxHeaderBytes + 1, nil, func() []int { return []int{streamFD(t)} }, ErrHeader},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ns, px := pair(t, syscall.SOCK_STREAM)
			fds := tc.fds()
			before := openFDs(t)
			raw(t, ns, tc.length, tc.body, fds...)
			_, f, err := Receive(px)
			if !errors.Is(err, tc.want) || f != nil {
				t.Fatalf("got %v, want %v", err, tc.want)
			}
			if after := openFDs(t); after > before {
				t.Errorf("%d descriptors leaked", after-before)
			}
		})
	}
}

func TestReceiveRefusesATruncatedMessage(t *testing.T) {
	b, _ := good.Marshal()
	ns, px := pair(t, syscall.SOCK_STREAM)
	raw(t, ns, len(b), b[:5], streamFD(t))
	_ = ns.CloseWrite()
	if _, _, err := Receive(px); !errors.Is(err, ErrChannelDown) {
		t.Fatalf("got %v", err)
	}
}

func TestSenderRefusesAfterTheChannelBroke(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	_ = px.Close()
	s := NewSender(ns)
	var err error
	for i := 0; i < 50 && err == nil; i++ {
		var c net.Conn
		c, err = s.Open(good)
		if c != nil {
			_ = c.Close()
		}
	}
	if !errors.Is(err, ErrChannelDown) {
		t.Fatalf("got %v", err)
	}
	if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
		t.Fatal("a broken sender sent again")
	}
	if _, err := s.Open(Header{}); !errors.Is(err, ErrHeader) {
		t.Fatalf("a bad header: %v", err)
	}
}

// TestOneFailedSendDoesNotBreakTheChannel: review B1-7. A send that wrote
// nothing and failed for a passing reason refuses only its own stream; the
// next stream reaches av-proxy whole.
func TestOneFailedSendDoesNotBreakTheChannel(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	real := s.write
	fail := true
	s.write = func(b, oob []byte) (int, error) {
		if fail {
			fail = false
			return 0, &net.OpError{Op: "write", Net: "unix", Err: os.NewSyscallError("sendmsg", syscall.ENOBUFS)}
		}
		return real(b, oob)
	}
	before := openFDs(t)
	if c, err := s.Open(good); !errors.Is(err, ErrSendFailed) || errors.Is(err, ErrChannelDown) || c != nil {
		t.Fatalf("first send: %v, want ErrSendFailed", err)
	}
	if after := openFDs(t); after > before {
		t.Errorf("%d descriptors leaked by the failed send", after-before)
	}
	c, err := s.Open(good)
	if err != nil {
		t.Fatalf("the send after a passing failure: %v", err)
	}
	defer func() { _ = c.Close() }()
	h, f, err := Receive(px)
	if err != nil || h != good {
		t.Fatalf("av-proxy got %+v, %v", h, err)
	}
	_ = f.Close()
}

// TestHalfAMessageOrAGoneChannelBreaksTheSender: a partial write leaves
// half a message in the stream, and EPIPE, ECONNRESET or a closed descriptor
// mean av-proxy's end is gone; every later send is then refused.
func TestHalfAMessageOrAGoneChannelBreaksTheSender(t *testing.T) {
	for name, write := range map[string]func(b, oob []byte) (int, error){
		"partial": func(b, oob []byte) (int, error) { return 3, nil },
		"partial+err": func(b, oob []byte) (int, error) {
			return 3, syscall.ENOBUFS
		},
		"EPIPE":      func(b, oob []byte) (int, error) { return 0, os.NewSyscallError("sendmsg", syscall.EPIPE) },
		"ECONNRESET": func(b, oob []byte) (int, error) { return 0, syscall.ECONNRESET },
		"closed":     func(b, oob []byte) (int, error) { return 0, net.ErrClosed },
	} {
		t.Run(name, func(t *testing.T) {
			ns, _ := pair(t, syscall.SOCK_STREAM)
			s := NewSender(ns)
			s.write = write
			if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
				t.Fatalf("got %v, want ErrChannelDown", err)
			}
			s.write = func(b, oob []byte) (int, error) { return len(b), nil }
			if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
				t.Fatalf("a broken sender sent again: %v", err)
			}
		})
	}
}

func FuzzUnmarshal(f *testing.F) {
	b, _ := good.Marshal()
	f.Add(b)
	f.Add([]byte(magic))
	f.Fuzz(func(t *testing.T, raw []byte) {
		h, err := Unmarshal(raw)
		if err != nil {
			return
		}
		again, err := h.Marshal()
		if err != nil || !bytes.Equal(again, raw) {
			t.Fatalf("accepted bytes do not round trip: %v", err)
		}
	})
}

// sendNothing stands in for the write: it reports the whole message sent,
// sends nothing, and so leaves the descriptor held by the Sender.
func sendNothing(b, oob []byte) (int, error) { return len(b), nil }

func pendingCount(s *Sender) int {
	s.pmu.Lock()
	defer s.pmu.Unlock()
	return len(s.pending)
}

func isBroken(s *Sender) bool {
	s.pmu.Lock()
	defer s.pmu.Unlock()
	return s.broken
}

// waitBroken waits for the acknowledgement reader to mark the channel
// broken; it polls the real state, with a deadline.
func waitBroken(t *testing.T, s *Sender) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !isBroken(s) {
		if time.Now().After(deadline) {
			t.Fatal("the channel was not marked broken")
		}
		time.Sleep(time.Millisecond)
	}
}

// waitEOF: c reads EOF, so no copy of its peer is left open.
func waitEOF(t *testing.T, c net.Conn) {
	t.Helper()
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := c.Read(make([]byte, 1)); n != 0 || !errors.Is(err, io.EOF) {
		t.Fatalf("read %d, %v; want EOF", n, err)
	}
}

func waitDone(t *testing.T, s *Sender) {
	t.Helper()
	select {
	case <-s.done:
	case <-time.After(5 * time.Second):
		t.Fatal("the acknowledgement reader did not end")
	}
}

func openHeld(t *testing.T, s *Sender, n int) []net.Conn {
	t.Helper()
	out := make([]net.Conn, 0, n)
	for i := 0; i < n; i++ {
		c, err := s.Open(good)
		if err != nil {
			t.Fatalf("open %d: %v", i, err)
		}
		t.Cleanup(func() { _ = c.Close() })
		out = append(out, c)
	}
	return out
}

// TestAnAcknowledgementReleasesTheOldestDescriptor: each acknowledgement
// closes exactly the oldest held descriptor, in send order.
func TestAnAcknowledgementReleasesTheOldestDescriptor(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	s.write = sendNothing
	locals := openHeld(t, s, 3)
	if _, err := px.Write([]byte{ackByte}); err != nil {
		t.Fatal(err)
	}
	waitEOF(t, locals[0])
	if got := pendingCount(s); got != 2 {
		t.Fatalf("%d pending, want 2", got)
	}
	_ = locals[1].SetReadDeadline(time.Now().Add(20 * time.Millisecond))
	if _, err := locals[1].Read(make([]byte, 1)); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the second stream ended early: %v", err)
	}
	if isBroken(s) {
		t.Fatal("a right acknowledgement broke the channel")
	}
}

// TestAWrongAcknowledgementBreaksTheChannel: security. Any byte but ackByte
// breaks the channel and closes every held descriptor.
func TestAWrongAcknowledgementBreaksTheChannel(t *testing.T) {
	for _, b := range []byte{0x00, ackByte + 1, 0xff} {
		ns, px := pair(t, syscall.SOCK_STREAM)
		s := NewSender(ns)
		s.write = sendNothing
		locals := openHeld(t, s, 3)
		if _, err := px.Write([]byte{b}); err != nil {
			t.Fatal(err)
		}
		for _, c := range locals {
			waitEOF(t, c)
		}
		waitBroken(t, s)
		if got := pendingCount(s); got != 0 {
			t.Fatalf("byte %#x: %d still pending", b, got)
		}
		if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
			t.Fatalf("byte %#x: open after it: %v", b, err)
		}
		// Review L1: the channel is ended at once, so av-proxy's Receive
		// returns instead of waiting for the next Open.
		_ = px.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, _, err := Receive(px); !errors.Is(err, io.EOF) {
			t.Fatalf("byte %#x: av-proxy's Receive gave %v, want EOF", b, err)
		}
		// The reader keeps draining, so av-proxy's writes never block.
		_ = px.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if _, err := px.Write(make([]byte, 64<<10)); err != nil {
			t.Fatalf("byte %#x: writes after the break: %v", b, err)
		}
	}
}

// TestAnAcknowledgementWithNothingPendingBreaksTheChannel: security.
func TestAnAcknowledgementWithNothingPendingBreaksTheChannel(t *testing.T) {
	t.Run("none sent", func(t *testing.T) {
		ns, px := pair(t, syscall.SOCK_STREAM)
		s := NewSender(ns)
		if _, err := px.Write([]byte{ackByte}); err != nil {
			t.Fatal(err)
		}
		waitBroken(t, s)
		if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
			t.Fatalf("open after it: %v", err)
		}
	})
	t.Run("one more than sent", func(t *testing.T) {
		ns, px := pair(t, syscall.SOCK_STREAM)
		s := NewSender(ns)
		s.write = sendNothing
		locals := openHeld(t, s, 2)
		if _, err := px.Write([]byte{ackByte, ackByte, ackByte}); err != nil {
			t.Fatal(err)
		}
		waitBroken(t, s)
		for _, c := range locals {
			waitEOF(t, c)
		}
		if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
			t.Fatalf("open after it: %v", err)
		}
	})
}

// TestTheChannelEndingClosesEveryHeldDescriptor: when av-proxy's end goes,
// or av-netstack closes its own, every held descriptor is closed and the
// acknowledgement reader ends.
func TestTheChannelEndingClosesEveryHeldDescriptor(t *testing.T) {
	for _, own := range []bool{false, true} {
		ns, px := pair(t, syscall.SOCK_STREAM)
		before := openFDs(t)
		s := NewSender(ns)
		s.write = sendNothing
		locals := openHeld(t, s, 5)
		if own {
			_ = ns.Close()
		} else {
			_ = px.Close()
		}
		for _, c := range locals {
			waitEOF(t, c)
		}
		waitDone(t, s)
		if got := pendingCount(s); got != 0 {
			t.Fatalf("own end %v: %d still pending", own, got)
		}
		if _, err := s.Open(good); !errors.Is(err, ErrChannelDown) {
			t.Fatalf("own end %v: open after it: %v", own, err)
		}
		for _, c := range locals {
			_ = c.Close()
		}
		if after := openFDs(t); after >= before {
			t.Errorf("own end %v: %d descriptors before, %d after", own, before, after)
		}
	}
}

// TestHeldDescriptorsAreBounded: at maxPending held descriptors Open refuses
// that one stream with ErrSendFailed and the channel stays whole.
func TestHeldDescriptorsAreBounded(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	s.write = sendNothing
	locals := openHeld(t, s, maxPending)
	before := openFDs(t)
	if c, err := s.Open(good); !errors.Is(err, ErrSendFailed) || c != nil {
		t.Fatalf("open past the bound: %v", err)
	}
	if after := openFDs(t); after > before {
		t.Errorf("%d descriptors leaked at the bound", after-before)
	}
	if isBroken(s) {
		t.Fatal("the bound broke the channel")
	}
	if _, err := px.Write([]byte{ackByte}); err != nil {
		t.Fatal(err)
	}
	waitEOF(t, locals[0])
	openHeld(t, s, 1)
	if _, err := s.Open(good); !errors.Is(err, ErrSendFailed) {
		t.Fatalf("open past the bound again: %v", err)
	}
}

// TestRefusedMessagesAreAcknowledged: security. A message read whole is
// acknowledged even when it is refused, so av-netstack never holds its
// descriptor for ever; a wrong length gets none (the channel is ended).
func TestRefusedMessagesAreAcknowledged(t *testing.T) {
	b, _ := good.Marshal()
	cases := []struct {
		name   string
		length int
		body   []byte
		fds    func() []int
		ack    bool
	}{
		{"no descriptor", len(b), b, func() []int { return nil }, true},
		{"two descriptors", len(b), b, func() []int { return []int{streamFD(t), streamFD(t)} }, true},
		{"bad header", len(b), append([]byte("XXXX"), b[4:]...), func() []int { return []int{streamFD(t)} }, true},
		{"a pipe, not a socket", len(b), b, func() []int { return []int{pipeFD(t)} }, true},
		{"zero length", 0, nil, func() []int { return []int{streamFD(t)} }, false},
		{"length too large", MaxHeaderBytes + 1, nil, func() []int { return []int{streamFD(t)} }, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ns, px := pair(t, syscall.SOCK_STREAM)
			raw(t, ns, tc.length, tc.body, tc.fds()...)
			if _, f, err := Receive(px); err == nil || f != nil {
				t.Fatalf("accepted: %v", err)
			}
			got := make([]byte, 2)
			if tc.ack {
				_ = ns.SetReadDeadline(time.Now().Add(5 * time.Second))
				if _, err := io.ReadFull(ns, got[:1]); err != nil || got[0] != ackByte {
					t.Fatalf("acknowledgement %#x, %v", got[0], err)
				}
			}
			// Receive has returned, so any byte it wrote is there already.
			_ = ns.SetReadDeadline(time.Now())
			if n, err := ns.Read(got); n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
				t.Fatalf("%d more bytes, %v", n, err)
			}
		})
	}
}

// TestTheProxyClosingAStreamIsSeen: once acknowledged, av-netstack holds no
// copy of the remote end, so av-proxy's close reaches the local end as EOF.
func TestTheProxyClosingAStreamIsSeen(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	c, err := s.Open(good)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	_, f, err := Receive(px)
	if err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
	waitEOF(t, c)
}

func pipeFD(t *testing.T) int {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Close(); _ = w.Close() })
	return int(r.Fd())
}

// rightsFD returns the one descriptor attached in oob.
func rightsFD(t *testing.T, oob []byte) int {
	t.Helper()
	msgs, err := syscall.ParseSocketControlMessage(oob)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("control message: %v", err)
	}
	fds, err := syscall.ParseUnixRights(&msgs[0])
	if err != nil || len(fds) != 1 {
		t.Fatalf("rights: %v", err)
	}
	return fds[0]
}

// ackDuringWrite stands in for the write: it has av-proxy acknowledge the
// message and waits until the Sender has taken that acknowledgement, all
// while the write call is still running. It then checks the descriptor
// being sent is still open and the same socket, since only the send may
// close it now (review M1), and returns n and err.
func ackDuringWrite(t *testing.T, s *Sender, px *net.UnixConn, n func([]byte) int, err error) func(b, oob []byte) (int, error) {
	return func(b, oob []byte) (int, error) {
		fd := rightsFD(t, oob)
		var st0 syscall.Stat_t
		if e := syscall.Fstat(fd, &st0); e != nil {
			t.Errorf("the descriptor was closed before the write: %v", e)
		}
		if _, e := px.Write([]byte{ackByte}); e != nil {
			t.Errorf("ack: %v", e)
		}
		deadline := time.Now().Add(5 * time.Second)
		for pendingCount(s) != 0 && !isBroken(s) {
			if time.Now().After(deadline) {
				t.Error("the acknowledgement was not taken")
				break
			}
			time.Sleep(time.Millisecond)
		}
		var st syscall.Stat_t
		if e := syscall.Fstat(fd, &st); e != nil || st.Ino != st0.Ino || st.Dev != st0.Dev {
			t.Errorf("the descriptor was closed while its write ran: %v", e)
		}
		return n(b), err
	}
}

// TestAnAcknowledgementBeforeTheWriteReturns: review M1. The send, not the
// reader, closes the held copy, once, after the write returns.
func TestAnAcknowledgementBeforeTheWriteReturns(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	s.write = ackDuringWrite(t, s, px, func(b []byte) int { return len(b) }, nil)
	before := openFDs(t)
	c, err := s.Open(good)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	waitEOF(t, c) // the send closed the only copy of the remote end
	_ = c.Close()
	if isBroken(s) {
		t.Fatal("an early acknowledgement broke the channel")
	}
	if after := openFDs(t); after > before {
		t.Errorf("%d descriptors leaked", after-before)
	}
}

// TestAnAcknowledgementForAMessageNeverSent: security, review M1. av-proxy
// cannot have read a message whose write failed, so its acknowledgement
// breaks the channel; the descriptor is closed exactly once.
func TestAnAcknowledgementForAMessageNeverSent(t *testing.T) {
	ns, px := pair(t, syscall.SOCK_STREAM)
	s := NewSender(ns)
	s.write = ackDuringWrite(t, s, px, func([]byte) int { return 0 }, syscall.ENOBUFS)
	before := openFDs(t)
	if c, err := s.Open(good); !errors.Is(err, ErrChannelDown) || c != nil {
		t.Fatalf("open: %v, want ErrChannelDown", err)
	}
	if !isBroken(s) || pendingCount(s) != 0 {
		t.Fatal("the channel is not broken")
	}
	if after := openFDs(t); after > before {
		t.Errorf("%d descriptors leaked", after-before)
	}
}
