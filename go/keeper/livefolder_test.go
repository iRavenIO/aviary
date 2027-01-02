package keeper

import (
	"context"
	"io"
	"net"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// A run with a live copy starts its program after the first copy, and ends after the last changes are on the Mac.
func TestARunWithALiveCopy(t *testing.T) {
	t.Parallel()
	ours, theirs := connPair(t, syscall.SOCK_STREAM)
	var mu sync.Mutex
	var order []string
	add := func(what string) {
		mu.Lock()
		defer mu.Unlock()
		order = append(order, what)
	}
	fail := 2 // the first two tries break off in the machine, as when the line breaks
	g := &guest{onStart: func(g *guest, s link.Start) { add("program"); stays(g, s) }}
	g.files = func(_ *guest, m link.Message, s *link.Stream) {
		l, is := m.(link.Live)
		if !is { // the base and the result
			t.Errorf("%T", m)
			_ = link.WriteMessage(s, link.Failed{Code: link.FailedOther, Error: "not here"})
			return
		}
		if l.Path != DefaultDir {
			t.Errorf("%+v", l)
		}
		_, _ = s.Write([]byte("the run says " + l.Phase))
		b := make([]byte, 4)
		if _, err := io.ReadFull(s, b); err != nil || string(b) != "done" {
			s.Reset(1)
			return
		}
		mu.Lock()
		if fail > 0 {
			fail--
			mu.Unlock()
			s.Reset(2)
			return
		}
		mu.Unlock()
		add(l.Phase)
		_ = s.CloseWrite()
	}
	mac := func(c net.Conn) {
		defer func() { _ = c.Close() }()
		head := make([]byte, len(pod.LineHead("files")))
		if _, err := io.ReadFull(c, head); err != nil || string(head) != pod.LineHead("files") {
			t.Errorf("%q %v", head, err)
			return
		}
		b := make([]byte, 32)
		n, _ := io.ReadAtLeast(c, b, len("the run says run"))
		if phase := strings.TrimPrefix(string(b[:n]), "the run says "); phase != link.LiveRun { // that one has no end
			_, _ = c.Write([]byte("done"))
		}
		_, _ = io.Copy(io.Discard, c)
	}
	asked := strings.Replace(lineAsked, `["sign","model"]`, `["files"]`, 1)
	b := newBench(t, strings.TrimSuffix(asked, "}")+`,"results":{"changes":false},"settings":{"run.filesystem.mode":"direct"}}`, g, func(c *Config) {
		c.Run.CreatedBy = bob
		e := &end{}
		var conn pod.Conn
		conn.Control, e.control = connPair(t, syscall.SOCK_STREAM)
		conn.Records, e.records = connPair(t, syscall.SOCK_STREAM)
		go e.serve()
		was := c.Connect
		c.Connect = func(ctx context.Context) (*pod.Conns, error) {
			all, err := was(ctx)
			if err == nil {
				all.Line, all.Streams = conn, pod.NewStreams(ours.(*net.UnixConn))
			}
			return all, err
		}
		go func() {
			for {
				c, err := pod.TakeStream(theirs.(*net.UnixConn))
				if err != nil {
					return
				}
				go mac(c)
			}
		}()
	})
	b.k.gateway.line.signing.pause = time.Millisecond
	b.k.gateway.line.up.Store(true)
	b.until(run.Running)
	_ = b.k.driver.Stop(context.Background(), bob)
	b.over()
	mu.Lock()
	defer mu.Unlock()
	if got := strings.Join(order, " "); got != "first program last" {
		t.Error(got)
	}
	text := b.core.text()
	for _, step := range []string{"begun", "over"} {
		if !strings.Contains(text, `"note":"live-folder"`) || !strings.Contains(text, `"step":"`+step+`"`) {
			t.Error("no record of", step)
		}
	}
}

// A policy that holds runs to a copy of their own forbids a live copy of a folder too.
func TestAPolicyForbidsALiveCopy(t *testing.T) {
	asked := strings.TrimSuffix(strings.Replace(lineAsked, `["sign","model"]`, `["files"]`, 1), "}")
	for body, good := range map[string]bool{
		asked + `}`: true,
		asked + `,"settings":{"run.filesystem.mode":"direct"}}`:                              true,
		asked + `,"settings":{"run.filesystem.mode":"isolated"}}`:                            false,
		strings.TrimSuffix(lineAsked, "}") + `,"settings":{"run.filesystem.mode":"direct"}}`: false,
	} {
		r, _, err := run.ParseRequest([]byte(body))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := (settings{most: 60}).Fold(t.Context(), r); (err == nil) != good {
			t.Errorf("%s: %v", body[len(request):], err)
		}
		for allowed, good := range map[string]bool{"isolated, direct": good, "isolated": false} {
			if allowed == "isolated" && strings.Contains(body, `"isolated"`) {
				continue // refused already, for another reason
			}
			held := settings{most: 60, cluster: document("house", "allow: {run.filesystem.mode: ["+allowed+"]}\n")}
			if _, err := held.Fold(t.Context(), r); (err == nil) != good {
				t.Errorf("%s: %s: %v", allowed, body[len(request):], err)
			}
		}
	}
}
