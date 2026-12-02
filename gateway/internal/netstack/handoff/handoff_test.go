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
