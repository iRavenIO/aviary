package passfd

import (
	"errors"
	"net"
	"os"
	"syscall"
	"testing"
	"time"
)

func unixPair(t *testing.T) (a, b *net.UnixConn) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	var out [2]*net.UnixConn
	for i, fd := range fds {
		f := os.NewFile(uintptr(fd), "pair")
		c, err := net.FileConn(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		out[i] = c.(*net.UnixConn)
		t.Cleanup(func() { _ = c.Close() })
	}
	return out[0], out[1]
}

// A byte on the channel that is no answer, or an answer nobody waits for,
// breaks the channel: every later Open is refused.
func TestAStrayAnswerBreaksTheChannel(t *testing.T) {
	for name, stray := range map[string]byte{"unasked answer": Ack, "other byte": 'x'} {
		t.Run(name, func(t *testing.T) {
			a, b := unixPair(t)
			ch := New(a)
			if _, err := b.Write([]byte{stray}); err != nil {
				t.Fatal(err)
			}
			// No stream is opened before the channel has read the byte: an
			// answer that meets a waiting stream is a real answer.
			deadline := time.Now().Add(5 * time.Second)
			for {
				ch.mu.Lock()
				broken := ch.broken
				ch.mu.Unlock()
				if broken {
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("the channel took the stray byte")
				}
				time.Sleep(time.Millisecond)
			}
			if c, err := ch.Open(); !errors.Is(err, ErrChannel) {
				if err == nil {
					_ = c.Close()
				}
				t.Fatalf("open after a stray byte: %v, want the channel error", err)
			}
		})
	}
}

func TestAStreamIsHandedOver(t *testing.T) {
	a, b := unixPair(t)
	ch := New(a)
	got := make(chan *os.File, 1)
	go func() { f, _ := Receive(b); got <- f }()
	near, err := ch.Open()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = near.Close() }()
	far := <-got
	if far == nil {
		t.Fatal("no stream arrived")
	}
	defer func() { _ = far.Close() }()
	if _, err := near.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	one := make([]byte, 1)
	if _, err := far.Read(one); err != nil || one[0] != 'x' {
		t.Fatalf("%q, %v", one, err)
	}
}
