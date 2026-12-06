package inject

import (
	"bufio"
	"io"
	"net"
	"net/http"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// stubMac is a loopback listener that reads one request per connection and
// then runs answer on the connection.
type stubMac struct {
	ln     net.Listener
	got    chan struct{}
	closed chan struct{}
}

func newStubMac(t *testing.T, answer func(net.Conn)) *stubMac {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	m := &stubMac{ln: ln, got: make(chan struct{}, 4), closed: make(chan struct{}, 4)}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer func() { _ = c.Close() }()
				if _, err := http.ReadRequest(bufio.NewReader(c)); err != nil {
					return
				}
				m.got <- struct{}{}
				answer(c)
			}()
		}
	}()
	return m
}

func (m *stubMac) port() int { return m.ln.Addr().(*net.TCPAddr).Port }

// waitFor waits for ch or fails after a generous bound; the bound only ends a
// test that would otherwise hang.
func waitFor(t *testing.T, ch <-chan struct{}, what string) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(30 * time.Second):
		t.Fatal(what)
	}
}

// Review of group 1, point a: leaving agent-mcp closes the upstream of an
// exchange to the Mac loopback that is still waiting for its answer.
func TestLeavingAgentMcpClosesTheLoopbackUpstream(t *testing.T) {
	var mac *stubMac
	mac = newStubMac(t, func(c net.Conn) {
		// Never answer; note when the gateway closes the connection.
		_, _ = io.Copy(io.Discard, c)
		mac.closed <- struct{}{}
	})
	e, _ := newTLSEnv(t)
	e.startAgentMcp(mac.port())
	b, err := header("http", policy.LoopbackName, mac.port(), policy.LoopbackRuleID(mac.port()), "").Marshal()
	if err != nil {
		t.Fatal(err)
	}
	client, server := net.Pipe()
	t.Cleanup(func() { _ = client.Close() })
	e.src.ch <- server
	go func() { _, _ = client.Write(append(b, loopbackPost(mac.port())...)) }()
	go func() { _, _ = io.Copy(io.Discard, client) }()
	waitFor(t, mac.got, "the request did not reach the Mac")
	e.switchedWith(wire.ModeOpen, testStart(wire.ModeOpen).Policy.Rules[0])
	waitFor(t, mac.closed, "the upstream to the Mac stayed open after leaving agent-mcp")
}

// Review of group 1, point c: an answer from the Mac loopback past the bound
// is cut, so the VM never receives all of it.
func TestLoopbackAnswerIsBounded(t *testing.T) {
	old := loopbackAnswerLimit
	loopbackAnswerLimit = 4096
	t.Cleanup(func() { loopbackAnswerLimit = old })
	const size = 64 << 10
	mac := newStubMac(t, func(c net.Conn) {
		_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Length: "+strconv.Itoa(size)+"\r\n\r\n")
		_, _ = c.Write([]byte(strings.Repeat("a", size)))
	})
	e, _ := newTLSEnv(t)
	e.startAgentMcp(mac.port())
	out := e.do(header("http", policy.LoopbackName, mac.port(), policy.LoopbackRuleID(mac.port()), ""), loopbackPost(mac.port()))
	if strings.Count(out, "a") >= size {
		t.Fatalf("the whole oversized answer reached the VM: %d bytes", len(out))
	}
}

// Review of group 2, point 3: a switch out of agent-mcp while the upstream is
// being dialled closes the new connection; the request never reaches the Mac.
func TestASwitchDuringTheDialClosesTheNewUpstream(t *testing.T) {
	// A bare listener: it notes how many bytes each connection carried before
	// the gateway closed it.
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	carried := make(chan int64, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		n, _ := io.Copy(io.Discard, c)
		_ = c.Close()
		carried <- n
	}()
	port := ln.Addr().(*net.TCPAddr).Port
	e, _ := newTLSEnv(t)
	e.startAgentMcp(port)
	old := beforeLoopbackInsert
	beforeLoopbackInsert = func() {
		// Runs on the exchange's goroutine: wait for the switch, no deadline.
		e.send(wire.SetMode{Mode: wire.ModeOpen, AgentRules: []wire.Rule{testStart(wire.ModeOpen).Policy.Rules[0]}})
		for e.mode() != wire.ModeOpen {
			runtime.Gosched()
		}
	}
	t.Cleanup(func() { beforeLoopbackInsert = old })
	b, err := header("http", policy.LoopbackName, port, policy.LoopbackRuleID(port), "").Marshal()
	if err != nil {
		t.Fatal(err)
	}
	client, server := net.Pipe()
	t.Cleanup(func() { _ = client.Close() })
	e.src.ch <- server
	go func() { _, _ = client.Write(append(b, loopbackPost(port)...)) }()
	go func() { _, _ = io.Copy(io.Discard, client) }()
	select {
	case n := <-carried:
		if n != 0 {
			t.Fatalf("the request reached the Mac after the switch (%d bytes)", n)
		}
	case <-time.After(30 * time.Second):
		// Only ends a test that would otherwise hang; it is not a timing check.
		t.Fatal("the upstream dialled during the switch stayed open")
	}
}
