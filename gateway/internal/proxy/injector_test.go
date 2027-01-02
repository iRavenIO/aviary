package proxy

import (
	"bufio"
	"bytes"
	"errors"
	"github.com/iRavenIO/aviary/gateway/internal/passfd"
	"io"
	"net"
	"os"
	"strings"
	"syscall"
	"testing"
)

func goodHeader() InjectorHeader {
	return InjectorHeader{RunID: testRunID, Scheme: "https", Host: "api.anthropic.com", Port: 443,
		RuleID: "anthropic", Slot: "anthropic"}
}

func TestInjectorHeaderRoundTrip(t *testing.T) {
	for _, h := range []InjectorHeader{
		goodHeader(),
		{RunID: testRunID, Scheme: "http", Host: "docs.example.com", Port: 8080},
		{RunID: testRunID, Scheme: "http", Host: "93.184.216.34", Port: 80, RuleID: "r1"},
	} {
		b, err := h.Marshal()
		if err != nil {
			t.Fatalf("%+v: %v", h, err)
		}
		got, err := UnmarshalInjectorHeader(b)
		if err != nil || got != h {
			t.Fatalf("got %+v, %v", got, err)
		}
		// The reader takes exactly the header and leaves what follows.
		br := bufio.NewReader(io.MultiReader(bytes.NewReader(b), strings.NewReader("GET")))
		got, err = ReadInjectorHeader(br)
		if err != nil || got != h {
			t.Fatalf("read: %+v, %v", got, err)
		}
		rest, _ := io.ReadAll(br)
		if string(rest) != "GET" {
			t.Fatalf("rest %q", rest)
		}
	}
}

func TestInjectorHeaderRefused(t *testing.T) {
	cases := map[string]func(*InjectorHeader){
		"no run id":         func(h *InjectorHeader) { h.RunID = "" },
		"run id with slash": func(h *InjectorHeader) { h.RunID = "a/b" },
		"scheme":            func(h *InjectorHeader) { h.Scheme = "ftp" },
		"host upper case":   func(h *InjectorHeader) { h.Host = "API.anthropic.com" },
		"host with port":    func(h *InjectorHeader) { h.Host = "api.anthropic.com:443" },
		"host with newline": func(h *InjectorHeader) { h.Host = "a.com\r\nx: y" },
		"empty host":        func(h *InjectorHeader) { h.Host = "" },
		"port zero":         func(h *InjectorHeader) { h.Port = 0 },
		"port high":         func(h *InjectorHeader) { h.Port = 65536 },
		"rule id upper":     func(h *InjectorHeader) { h.RuleID = "Rule" },
		"slot without rule": func(h *InjectorHeader) { h.RuleID = "" },
		"slot over http":    func(h *InjectorHeader) { h.Scheme = "http" },
		"slot with space":   func(h *InjectorHeader) { h.Slot = "a b" },
		"slot too long":     func(h *InjectorHeader) { h.Slot = strings.Repeat("a", 65) },
	}
	for name, f := range cases {
		h := goodHeader()
		f(&h)
		if _, err := h.Marshal(); !errors.Is(err, ErrInjectorHeader) {
			t.Errorf("%s: Marshal %v", name, err)
		}
	}
	good, _ := goodHeader().Marshal()
	bad := map[string][]byte{
		"empty":     nil,
		"magic":     append([]byte("XXXX"), good[4:]...),
		"version":   append(append([]byte(nil), good[:4]...), append([]byte{9}, good[5:]...)...),
		"truncated": good[:len(good)-1],
		"trailing":  append(append([]byte(nil), good...), 0),
	}
	for name, b := range bad {
		if _, err := UnmarshalInjectorHeader(b); !errors.Is(err, ErrInjectorHeader) {
			t.Errorf("%s: Unmarshal %v", name, err)
		}
	}
	if _, err := ReadInjectorHeader(bytes.NewReader(good[:3])); err == nil {
		t.Error("short read accepted")
	}
}

func FuzzInjectorHeader(f *testing.F) {
	good, _ := goodHeader().Marshal()
	f.Add(good)
	f.Add([]byte("AVPI"))
	f.Add([]byte{})
	f.Fuzz(func(t *testing.T, b []byte) {
		h, err := UnmarshalInjectorHeader(b)
		if err != nil {
			if !errors.Is(err, ErrInjectorHeader) {
				t.Fatalf("error %v not ErrInjectorHeader", err)
			}
			return
		}
		if h.Validate() != nil {
			t.Fatal("decoded a header that fails Validate")
		}
		again, err := h.Marshal()
		if err != nil || !bytes.Equal(again, b) {
			t.Fatalf("not canonical: %v", err)
		}
		r, err := ReadInjectorHeader(bytes.NewReader(b))
		if err != nil || r != h {
			t.Fatalf("ReadInjectorHeader differs: %v", err)
		}
		if len(b) > MaxInjectorHeaderBytes {
			t.Fatal("over the size limit")
		}
	})
}

func unixPair(t *testing.T) (*net.UnixConn, *net.UnixConn) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	conv := func(fd int) *net.UnixConn {
		f := os.NewFile(uintptr(fd), "pair")
		c, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = c.Close() })
		return c.(*net.UnixConn)
	}
	return conv(fds[0]), conv(fds[1])
}

func TestInjectorChannel(t *testing.T) {
	a, b := unixPair(t)
	ch := NewInjectorChannel(a)
	local, err := ch.Open()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = local.Close() }()
	f, err := ReceiveInjectorStream(b)
	if err != nil {
		t.Fatal(err)
	}
	remote, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = remote.Close() }()
	go func() { _, _ = local.Write([]byte("ping")) }()
	buf := make([]byte, 4)
	if _, err := io.ReadFull(remote, buf); err != nil || string(buf) != "ping" {
		t.Fatalf("got %q, %v", buf, err)
	}

	// The channel ends between messages: io.EOF.
	_ = a.Close()
	if _, err := ReceiveInjectorStream(b); !errors.Is(err, io.EOF) {
		t.Fatalf("after close: %v", err)
	}
	// A send on a closed channel breaks it for good.
	if _, err := ch.Open(); !errors.Is(err, ErrInjectorChannel) {
		t.Fatalf("open on closed: %v", err)
	}
	if _, err := ch.Open(); !errors.Is(err, ErrInjectorChannel) {
		t.Fatalf("second open on closed: %v", err)
	}
}

func TestInjectorChannelRefusesBadMessages(t *testing.T) {
	t.Run("no descriptor", func(t *testing.T) {
		a, b := unixPair(t)
		go func() { _, _ = a.Write([]byte(passfd.Message)) }()
		if _, err := ReceiveInjectorStream(b); !errors.Is(err, ErrInjectorMessage) {
			t.Fatalf("got %v", err)
		}
	})
	t.Run("wrong text", func(t *testing.T) {
		a, b := unixPair(t)
		x, y := unixPair(t)
		_ = y
		f, _ := x.File()
		defer func() { _ = f.Close() }()
		fd := int(f.Fd())
		done := make(chan struct{})
		go func() { _, _, _ = a.WriteMsgUnix([]byte("XXXX"), syscall.UnixRights(fd), nil); close(done) }()
		if _, err := ReceiveInjectorStream(b); !errors.Is(err, ErrInjectorMessage) {
			t.Fatalf("got %v", err)
		}
		<-done
	})
	t.Run("two descriptors", func(t *testing.T) {
		a, b := unixPair(t)
		x, y := unixPair(t)
		fx, _ := x.File()
		fy, _ := y.File()
		defer func() { _ = fx.Close(); _ = fy.Close() }()
		fdx, fdy := int(fx.Fd()), int(fy.Fd())
		done := make(chan struct{})
		go func() {
			_, _, _ = a.WriteMsgUnix([]byte(passfd.Message), syscall.UnixRights(fdx, fdy), nil)
			close(done)
		}()
		if _, err := ReceiveInjectorStream(b); !errors.Is(err, ErrInjectorMessage) {
			t.Fatalf("got %v", err)
		}
		<-done
	})
}
