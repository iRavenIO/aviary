package inject

import (
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const keyRequest = "GET /user?secret=1 HTTP/1.1\r\nhost: " + apiHost + "\r\nauthorization: Bearer " + keyPlaceholder + "\r\n\r\n"

// questions waits until n questions were asked and returns all of them.
func (e *env) questions(n int) []wire.KeyQuestion {
	e.t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		var out []wire.KeyQuestion
		for _, m := range e.recordList() {
			if q, ok := m.(wire.KeyQuestion); ok {
				out = append(out, q)
			}
		}
		if len(out) >= n {
			return out
		}
		if time.Now().After(deadline) {
			e.t.Fatalf("%d questions, want %d", len(out), n)
		}
	}
}

func (e *env) ask() chan int {
	out := make(chan int, 1)
	go func() {
		out <- status(e.t, e.do(header("https", apiHost, 443, ruleAPI, keySlot), keyRequest))
	}()
	return out
}

func TestAKeyWaitsForThePerson(t *testing.T) {
	e := keyEnv(t, apiHost)
	first := e.ask()
	q := e.questions(1)[0]
	if q.Slot != keySlot || q.Host != apiHost || q.Method != "GET" || q.Path != "/user" {
		t.Fatalf("question %+v", q)
	}
	if e.up.got() != "" {
		t.Error("a request left before the answer")
	}
	e.send(wire.KeyAnswer{ID: q.ID, Answer: wire.KeyOnce})
	if got := <-first; got != 200 {
		t.Errorf("after once: %d", got)
	}
	second := e.ask()
	q = e.questions(2)[1]
	e.send(wire.KeyAnswer{ID: q.ID, Answer: wire.KeyRun})
	if got := <-second; got != 200 {
		t.Errorf("after run: %d", got)
	}
	if got := <-e.ask(); got != 200 {
		t.Errorf("after the run was allowed: %d", got)
	}
	if n := len(e.questions(2)); n != 2 {
		t.Errorf("%d questions, want 2", n)
	}
	// The other host of the key was allowed for the project.
	out := e.do(header("https", gitHost, 443, ruleGit, keySlot), "GET /r HTTP/1.1\r\nhost: "+gitHost+"\r\nauthorization: Bearer "+keyPlaceholder+"\r\n\r\n")
	if status(t, out) != 200 {
		t.Errorf("answer %q", out)
	}
	end := e.stop()
	var uses []string
	for _, m := range e.recordList() {
		if u, ok := m.(wire.KeyUse); ok {
			uses = append(uses, u.Slot+" "+u.Host)
		}
	}
	if len(uses) != 2 || uses[0] != keySlot+" "+apiHost || uses[1] != keySlot+" "+gitHost {
		t.Errorf("uses %q", uses)
	}
	e.checkNoSecret(end)
}

func TestARefusedKeyIsNotAskedForAgain(t *testing.T) {
	e := keyEnv(t, apiHost)
	first := e.ask()
	e.send(wire.KeyAnswer{ID: e.questions(1)[0].ID, Answer: wire.KeyRefuse})
	if got := <-first; got != 403 {
		t.Errorf("after the refusal: %d", got)
	}
	out := e.do(header("https", apiHost, 443, ruleAPI, keySlot), keyRequest)
	if status(t, out) != 403 || !strings.Contains(out, ReasonKeyRefused) {
		t.Errorf("answer %q", out)
	}
	if n := len(e.questions(1)); n != 1 || e.up.got() != "" {
		t.Errorf("%d questions, upstream got %q", n, e.up.got())
	}
	// A request without the key needs no question.
	out = e.do(header("https", apiHost, 443, ruleAPI, keySlot), "GET /r HTTP/1.1\r\nhost: "+apiHost+"\r\n\r\n")
	if status(t, out) != 200 {
		t.Errorf("answer %q", out)
	}
	e.checkNoSecret(e.stop())
}

func TestTwoRequestsGiveOneQuestionAndTheKeyOfTheAnswer(t *testing.T) {
	e := keyEnv(t, apiHost)
	first, second := e.ask(), e.ask()
	q := e.questions(1)[0]
	time.Sleep(50 * time.Millisecond)
	const next = secretMarker + "-next"
	e.send(wire.SetCredential{Slot: keySlot, Secret: wire.NewSecret([]byte(next))})
	e.send(wire.KeyAnswer{ID: q.ID + 7, Answer: wire.KeyRun})
	e.send(wire.KeyAnswer{ID: q.ID, Answer: wire.KeyOnce})
	if a, b := <-first, <-second; a != 200 || b != 200 {
		t.Errorf("answers %d and %d", a, b)
	}
	if n := len(e.questions(1)); n != 1 {
		t.Errorf("%d questions, want 1", n)
	}
	if got := strings.Count(e.up.got(), "authorization: Bearer "+next+"\r\n"); got != 2 {
		t.Errorf("the new key went out %d times, want 2", got)
	}
	if err := e.stop(); err != nil {
		t.Error(err)
	}
}

func TestTheEndOfTheRunRefusesAWaitingRequest(t *testing.T) {
	e := keyEnv(t, apiHost)
	first := make(chan struct{})
	go func() {
		defer close(first)
		_ = e.do(header("https", apiHost, 443, ruleAPI, keySlot), keyRequest)
	}()
	e.questions(1)
	begin := time.Now()
	if err := e.stop(); err != nil {
		t.Error(err)
	}
	<-first
	if e.up.got() != "" || time.Since(begin) > StopGrace {
		t.Errorf("upstream got %q after %v", e.up.got(), time.Since(begin))
	}
}
