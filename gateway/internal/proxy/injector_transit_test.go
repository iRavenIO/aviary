package proxy

import (
	"errors"
	"io"
	"net"
	"sync"
	"testing"
	"time"
)

// A stream that waits in the channel while av-injector is slow keeps its
// bytes. On macOS a socket closed by its sender while it is in transit reads
// end of file at the receiver; the channel holds the sent end until the
// receiver answers (M3 task 22).
func TestStreamsSurviveASlowReceiver(t *testing.T) {
	a, b := unixPair(t)
	ch := NewInjectorChannel(a)
	const total = 2000
	lost := 0
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < total; i++ {
			if i%50 == 0 {
				time.Sleep(2 * time.Millisecond)
			}
			f, err := ReceiveInjectorStream(b)
			if err != nil {
				t.Errorf("receive %d: %v", i, err)
				return
			}
			c, err := net.FileConn(f)
			_ = f.Close()
			if err != nil {
				t.Errorf("stream %d: %v", i, err)
				return
			}
			_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
			buf := make([]byte, 5)
			if _, err := io.ReadFull(c, buf); err != nil || string(buf) != "hello" {
				lost++
			}
			_, _ = c.Write([]byte("k"))
			_ = c.Close()
		}
	}()
	sem := make(chan struct{}, 8)
	for i := 0; i < total; i++ {
		sem <- struct{}{}
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer func() { <-sem }()
			c, err := ch.Open()
			if err != nil {
				t.Errorf("open: %v", err)
				return
			}
			_, _ = c.Write([]byte("hello"))
			_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
			one := make([]byte, 1)
			if _, err := io.ReadFull(c, one); err != nil {
				t.Errorf("answer: %v", err)
			}
			_ = c.Close()
		}()
	}
	wg.Wait()
	if lost != 0 {
		t.Fatalf("%d of %d streams lost their bytes", lost, total)
	}
}

// Once av-injector has answered, av-proxy holds no copy of the sent end, so
// it sees the stream end when av-injector closes it.
func TestProxySeesTheEndOfAnAnsweredStream(t *testing.T) {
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
	_ = f.Close()
	_ = local.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := local.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("read after the far end closed: %v, want end of file", err)
	}
}

// A byte on the channel that is no answer, or an answer nobody waits for,
// breaks the channel: every later Open is refused.
func TestAStrayAnswerBreaksTheChannel(t *testing.T) {
	for name, stray := range map[string]byte{"unasked answer": streamAck, "other byte": 'x'} {
		t.Run(name, func(t *testing.T) {
			a, b := unixPair(t)
			ch := NewInjectorChannel(a)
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
			if c, err := ch.Open(); !errors.Is(err, ErrInjectorChannel) {
				if err == nil {
					_ = c.Close()
				}
				t.Fatalf("open after a stray byte: %v, want the channel error", err)
			}
		})
	}
}
