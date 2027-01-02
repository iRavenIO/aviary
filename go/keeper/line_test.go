package keeper

import (
	"context"
	"encoding/base64"
	"io"
	"net"
	"net/http"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

var (
	lineAsked  = strings.TrimSuffix(request, "}") + `,"line":{"pin":"sha384:` + strings.Repeat("ab", 48) + `","channels":["sign","model"]}}`
	linePublic = base64.StdEncoding.EncodeToString(append(make([]byte, 95), 1))
)

const (
	linkName = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	linePath = "/line?link="
)

// lineEnd stands for av-line. It gives the name of each link, and then every byte of a connection back.
type lineEnd struct {
	*end
	links chan string
}

// withLineEnd gives the helpers of a bench one more.
func withLineEnd(t *testing.T, c *Config) *lineEnd {
	e := &lineEnd{end: &end{}, links: make(chan string, 8)}
	var conn pod.Conn
	conn.Control, e.control = connPair(t, syscall.SOCK_STREAM)
	conn.Records, e.records = connPair(t, syscall.SOCK_STREAM)
	ours, theirs := connPair(t, syscall.SOCK_STREAM)
	was := c.Connect
	c.Connect = func(ctx context.Context) (*pod.Conns, error) {
		all, err := was(ctx)
		if err == nil {
			all.Line, all.Streams = conn, pod.NewStreams(ours.(*net.UnixConn))
		}
		return all, err
	}
	go e.serve()
	go func() {
		for {
			s, err := pod.TakeStream(theirs.(*net.UnixConn))
			if err != nil {
				return
			}
			go func() {
				defer func() { _ = s.Close() }()
				name := make([]byte, len(linkName)+1)
				if _, err := io.ReadFull(s, name); err == nil {
					e.links <- string(name)
					_, _ = io.Copy(s, s)
				}
			}()
		}
	}()
	return e
}

func (e *lineEnd) says(t *testing.T, m pod.Message) {
	t.Helper()
	if err := pod.Send(e.records, m); err != nil {
		t.Fatal(err)
	}
}

func TestTheLineToTheMac(t *testing.T) {
	t.Parallel()
	change, h, _ := withCalls(t)
	var e *lineEnd
	b := newBench(t, lineAsked, &guest{onStart: stays}, func(c *Config) { change(c); c.Run.CreatedBy = bob; e = withLineEnd(t, c) })
	b.until(run.Running)
	path := "/runs/" + b.cfg.Run.ID

	status, out := h.call(&bob, http.MethodGet, path+"/sealing-key", "", "")
	text, _ := out["statement"].(string)
	statement, _ := base64.StdEncoding.DecodeString(text)
	if status != http.StatusOK || string(statement) != `{"keys":["`+linePublic+`"]}` {
		t.Fatalf("the key of the line: %d %s %v", status, statement, out)
	}
	u, out := h.streamAs(&bob, path+linePath+linkName, lineProtocol)
	if u == nil {
		t.Fatal(out)
	}
	if got := <-e.links; got != linkName+"\n" {
		t.Errorf("the name of the link: %q", got)
	}
	u.raw(0x82, []byte("sealed"))
	if kind, rest := u.next(); string(kind)+string(rest) != "sealed" {
		t.Errorf("%q %q", kind, rest)
	}
	for name, one := range map[string]struct {
		by             run.Actor
		link, protocol string
		code           run.Code
	}{
		"another person":   {run.Actor{Kind: "person", ID: "eve", VouchedBy: "cluster"}, linkName, lineProtocol, run.InvalidAccess},
		"no name":          {bob, "", lineProtocol, run.InvalidRequest},
		"a name of a file": {bob, "..%2F..%2FABCDEFGHIJKLMNOPQRST", lineProtocol, run.InvalidRequest},
		"a line feed":      {bob, linkName + "%0A", lineProtocol, run.InvalidRequest},
		"another protocol": {bob, linkName, subprotocol, run.InvalidRequest},
	} {
		if got, out := h.streamAs(&one.by, path+linePath+one.link, one.protocol); got != nil || codeOf(out) != string(one.code) {
			t.Errorf("%s: %v", name, out)
		}
	}
	for range mostLineConns - 1 {
		if more, out := h.streamAs(&bob, path+linePath+linkName, lineProtocol); more == nil {
			t.Fatal(out)
		}
	}
	if more, out := h.streamAs(&bob, path+linePath+linkName, lineProtocol); more != nil || codeOf(out) != string(run.LimitReached) {
		t.Errorf("one too many: %v", out)
	}
	if kinds := e.kinds(); kinds != "line-config" {
		t.Error("av-line got", kinds)
	}

	_ = b.k.driver.Stop(context.Background(), bob)
	b.ends(run.Interrupted, run.EndStopped)
	if kinds := e.kinds(); kinds != "line-config stop" {
		t.Error("av-line got", kinds)
	}
	if text := b.core.text(); !strings.Contains(text, `"channels":["sign","model"],"note":"line","step":"allowed"`) {
		t.Error("the record of the start does not name the channels")
	}
}

func TestTheStateOfTheLineIsRecorded(t *testing.T) {
	t.Parallel()
	l := newMacLine(&run.LineRequest{})
	l.every = time.Millisecond
	steps, began := make(chan any, 8), make(chan struct{})
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	l.up.Store(true)
	go l.tell(ctx, func() bool {
		select {
		case <-began:
			return true
		default:
			return false
		}
	}, func(_ context.Context, r run.Record) error { steps <- r.Attrs["step"]; return nil })
	time.Sleep(20 * time.Millisecond)
	if len(steps) != 0 {
		t.Fatal("recorded before the program began")
	}
	close(began)
	if got := <-steps; got != "up" {
		t.Error(got)
	}
	l.up.Store(false)
	if got := <-steps; got != "down" {
		t.Error(got)
	}

	// The first change is told at once, and the next only after the whole time.
	l = newMacLine(&run.LineRequest{})
	l.every = 5 * time.Second
	l.up.Store(true)
	first := make(chan any, 8)
	go l.tell(ctx, func() bool { return true }, func(_ context.Context, r run.Record) error { first <- r.Attrs["step"]; return nil })
	begin := time.Now()
	if got := <-first; got != "up" || time.Since(begin) > 4*time.Second {
		t.Errorf("%v after %s", got, time.Since(begin))
	}
}

func TestARunWithoutALine(t *testing.T) {
	t.Parallel()
	change, h, _ := withCalls(t)
	b := newBench(t, request, &guest{onStart: stays}, func(c *Config) { change(c); c.Run.CreatedBy = bob })
	b.until(run.Running)
	if got, out := h.streamAs(&bob, "/runs/"+b.cfg.Run.ID+linePath+linkName, lineProtocol); got != nil || codeOf(out) != string(run.NotOffered) {
		t.Error(out)
	}
	if status, _ := h.call(&bob, http.MethodGet, "/runs/"+b.cfg.Run.ID+"/sealing-key", "", ""); status == http.StatusOK {
		t.Error("a running run without a line gives a key")
	}
}

func TestALostLineHelperEndsTheRun(t *testing.T) {
	t.Parallel()
	var e *lineEnd
	b := newBench(t, lineAsked, &guest{onStart: stays}, func(c *Config) { e = withLineEnd(t, c) })
	b.until(run.Running)
	e.says(t, pod.RulesSet{Number: 1})
	b.ends(run.Interrupted, run.EndKeeperLost)
}

// A run with a line that waits for its variables and for no value: the injector is not asked for a key, which would end it.
func TestTheKeyOfTheLineWhileTheRunWaits(t *testing.T) {
	t.Parallel()
	content := `{"nonce":"` + strings.Repeat("A", 43) + `=","variables":{"A":"b"}}`
	asked := strings.TrimSuffix(lineAsked, "}") + `,"inputs":{"environment":{"bytes":` + jsonNumber(len(content)) + `,"digest":"` + run.DigestOf([]byte(content)) + `"}}}`
	b := newBench(t, asked, &guest{onStart: stays}, func(c *Config) { withLineEnd(t, c) })
	b.until(run.Waiting)
	if _, err := b.k.sealingKey(context.Background()); err != nil {
		t.Fatal(err)
	}
	if kinds := b.h.ends["injector"].kinds(); strings.Contains(kinds, "make-sealing-key") {
		t.Errorf("the injector got %s", kinds)
	}
}
