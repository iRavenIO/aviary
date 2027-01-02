package keeper

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"net"
	"net/http"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/line/sign"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

func sshText(parts ...string) []byte {
	var out []byte
	for _, p := range parts {
		out = append(binary.BigEndian.AppendUint32(out, uint32(len(p))), p...)
	}
	return out
}

// signer stands for av-line and the Mac behind it. A nil answer is a line that broke.
type signer struct {
	asked   chan sign.Ask
	answers chan *sign.Answer
}

func (s *signer) serve(streams *net.UnixConn) {
	for {
		c, err := pod.TakeStream(streams)
		if err != nil {
			return
		}
		go func() {
			defer func() { _ = c.Close() }()
			head := make([]byte, len(pod.LineHead("sign")))
			if _, err := c.Read(head); err != nil || string(head) != pod.LineHead("sign") {
				return
			}
			ask, err := sign.ReadAsk(c)
			if err != nil {
				return
			}
			s.asked <- ask
			if a := <-s.answers; a != nil {
				_ = sign.WriteAnswer(c, *a)
			}
		}()
	}
}

func TestAProgramAsksForASignature(t *testing.T) {
	t.Parallel()
	public, _, _ := ed25519.GenerateKey(rand.Reader)
	key := sshText("ssh-ed25519", string(public))
	hostPublic, host, _ := ed25519.GenerateKey(rand.Reader)
	hostKey := sshText("ssh-ed25519", string(hostPublic))
	wish := func(data []byte) []byte {
		return append(append([]byte{13}, sshText(string(key), string(data))...), 0, 0, 0, 0)
	}
	commit := wish(append([]byte("SSHSIG"), sshText("git", "", "sha256", strings.Repeat("x", 32))...))
	signIn := func(session string) []byte {
		data := append(append(sshText(session), 50), sshText("git", "ssh-connection", "publickey")...)
		return wish(append(append(data, 1), sshText("ssh-ed25519", string(key))...))
	}
	signed := append([]byte{14}, sshText("signature")...)

	change, h, _ := withCalls(t)
	mac := &signer{asked: make(chan sign.Ask, 8), answers: make(chan *sign.Answer, 8)}
	e := &end{}
	g := &guest{onStart: stays}
	b := newBench(t, strings.Replace(lineAsked, `"channels":`, `"ssh_key":"ssh-ed25519 `+base64.StdEncoding.EncodeToString(key)+`","channels":`, 1), g, func(c *Config) {
		change(c)
		c.Run.CreatedBy = bob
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
		go mac.serve(theirs.(*net.UnixConn))
	})
	b.k.gateway.line.signing.pause = 10 * time.Millisecond
	b.until(run.Running)
	k := b.k.gateway.line
	path := "/runs/" + b.cfg.Run.ID

	says := func(m pod.Message) {
		t.Helper()
		if err := pod.Send(b.h.ends["proxy"].records, m); err != nil {
			t.Fatal(err)
		}
	}
	number := 0
	ask := func(message []byte) (*link.Stream, chan string) {
		number++
		s := g.open(link.SignChannel, string(rune('a'+number)))
		if err := link.WriteSigned(s, message); err != nil {
			t.Error(err)
		}
		out := make(chan string, 1)
		go func() {
			reply, err := link.ReadSigned(s)
			if err != nil {
				out <- "gone"
			} else {
				out <- string(reply)
			}
		}()
		return s, out
	}

	// The program sees the key that the person chose, also without the line.
	_, list := ask(sign.List())
	if got := <-list; got != string(sign.Listed(key, "aviary")) {
		t.Errorf("the keys are %q", got)
	}

	// Without the line the program waits, and the place shows for what. Nobody can answer it there.
	_, out := ask(commit)
	var id string
	eventually(t, "the question is shown", func() bool {
		_, body := h.call(&bob, http.MethodGet, path+"/access-requests", "", "")
		all, _ := body["access_requests"].([]any)
		if len(all) != 1 {
			return false
		}
		q := all[0].(map[string]any)
		id, _ = q["id"].(string)
		return q["kind"] == "ssh" && q["target"] == "a commit or a tag" && len(q["answers"].([]any)) == 0
	})
	if status, body := h.call(&bob, http.MethodPost, path+"/access-requests/"+id+"/answer", "", `{"answer":"once"}`); codeOf(body) != string(run.NotOffered) {
		t.Errorf("an answer at the place: %d %v", status, body)
	}
	if len(mac.asked) != 0 {
		t.Error("it went on a line that does not stand")
	}
	// It breaks under the question once. The question goes on the line again.
	mac.answers <- nil
	mac.answers <- &sign.Answer{Message: signed, Scope: sign.Once}
	k.up.Store(true)
	if got := <-out; got != string(signed) {
		t.Errorf("the signature of a commit is %q", got)
	}
	<-mac.asked
	if a := <-mac.asked; a.Server != nil || string(a.Message) != string(commit) {
		t.Errorf("the Mac got %+v", a)
	}

	// A connection: the record of the gateway names the server, and only one that proves itself.
	session := strings.Repeat("s", 32)
	says(pod.SSHStream{ID: 7, Name: "git.example", Open: true})
	says(pod.SSHSession{ID: 7, Name: "git.example", HostKey: hostKey, Signature: sshText("ssh-ed25519", string(ed25519.Sign(host, []byte(session))))})
	mac.answers <- &sign.Answer{Refused: sign.Denied, Scope: sign.Session}
	_, out = ask(signIn(session))
	if got := <-out; got != string(sign.Failure()) {
		t.Errorf("a denied signature is %q", got)
	}
	if a := <-mac.asked; a.Server == nil || a.Server.Name != "git.example" {
		t.Errorf("the Mac got %+v", a)
	}
	_, out = ask(signIn(strings.Repeat("o", 32)))
	if got := <-out; got != string(sign.Failure()) || len(mac.asked) != 0 {
		t.Errorf("a connection that nobody has: %q, asked %d", got, len(mac.asked))
	}
	other := append(append([]byte{13}, sshText(string(hostKey), string(append([]byte("SSHSIG"), sshText("git", "", "sha256", strings.Repeat("x", 32))...)))...), 0, 0, 0, 0)
	_, out = ask(other)
	if got := <-out; got != string(sign.Failure()) || len(mac.asked) != 0 {
		t.Errorf("another key: %q", got)
	}
	_, out = ask(wish([]byte("anything")))
	if got := <-out; got != string(sign.Failure()) || len(mac.asked) != 0 {
		t.Errorf("a text without a use: %q", got)
	}

	// The program is gone, so its question is.
	s, _ := ask(commit)
	<-mac.asked
	_ = s.Close()
	eventually(t, "the question is taken back", func() bool { return len(k.signing.asked()) == 0 })

	_ = b.k.driver.Stop(context.Background(), bob)
	b.ends(run.Interrupted, run.EndStopped)
	text := b.core.text()
	for _, want := range []string{`"answer":"once"`, `"target":"git@git.example"`, `"step":"dropped"`, `"hostKey":"SHA256:`, `"kind":"ssh"`} {
		if !strings.Contains(text, want) {
			t.Errorf("the log has no %s", want)
		}
	}
	if strings.Contains(text, "signature\\u") || strings.Count(text, `"step":"raised"`) != 3 {
		t.Errorf("the log has %d questions", strings.Count(text, `"step":"raised"`))
	}
}

func TestAGuestWithoutALineAsksForNoSignature(t *testing.T) {
	t.Parallel()
	g := &guest{onStart: stays}
	b := newBench(t, request, g, nil)
	b.until(run.Running)
	_ = link.WriteSigned(g.open(link.SignChannel, "a"), sign.List())
	b.ends(run.Failed, run.EndMachineLost)
}
