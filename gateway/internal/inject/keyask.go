package inject

import (
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// KeyAnswerTimeout is how long a request waits for the person. aviaryd
// answers earlier; this holds when it does not.
const KeyAnswerTimeout = 6 * time.Minute

// keyUse is one key on one host, the unit the person decides about.
type keyUse struct{ slot, host string }

// keyAsks holds the questions of this run about keys of the person. Requests
// for the same key and host wait for one question.
type keyAsks struct {
	mu      sync.Mutex
	next    uint64
	closed  bool
	settled map[keyUse]bool
	open    map[keyUse]*keyAsk
	used    map[keyUse]bool
}

type keyAsk struct {
	id      uint64
	done    chan struct{}
	allowed bool // set before done is closed
}

// mayUseKey reports whether the key of slot may go into req. It blocks while
// the person is asked. The caller holds no lock.
func (s *Server) mayUseKey(slot string, req *httpcanon.Request) bool {
	a := &s.asks
	use := keyUse{slot, req.Host}
	a.mu.Lock()
	if allowed, ok := a.settled[use]; ok {
		a.mu.Unlock()
		return allowed
	}
	if a.closed {
		a.mu.Unlock()
		return false
	}
	ask := a.open[use]
	isNew := ask == nil
	if isNew {
		a.next++
		ask = &keyAsk{id: a.next, done: make(chan struct{})}
		if a.open == nil {
			a.open = make(map[keyUse]*keyAsk)
		}
		a.open[use] = ask
	}
	a.mu.Unlock()
	if isNew {
		s.record(wire.KeyQuestion{
			Ts: s.micros(), ID: ask.id, Slot: slot, Host: req.Host,
			Method: req.Method, Path: questionPath(req.Target),
		})
	}
	timer := time.NewTimer(KeyAnswerTimeout)
	defer timer.Stop()
	select {
	case <-ask.done:
	case <-timer.C:
		a.answer(wire.KeyAnswer{ID: ask.id, Answer: wire.KeyRefuse})
		<-ask.done
	}
	return ask.allowed
}

// keyUsed records the first use of the key of slot on host in this run.
func (s *Server) keyUsed(slot, host string) {
	a := &s.asks
	a.mu.Lock()
	known := a.used[keyUse{slot, host}]
	if !known {
		if a.used == nil {
			a.used = make(map[keyUse]bool)
		}
		a.used[keyUse{slot, host}] = true
	}
	a.mu.Unlock()
	if !known {
		s.record(wire.KeyUse{Ts: s.micros(), Slot: slot, Host: host})
	}
}

// answer settles the open question m.ID. An answer to no open question
// changes nothing: it may come after the limit.
func (a *keyAsks) answer(m wire.KeyAnswer) {
	a.mu.Lock()
	defer a.mu.Unlock()
	for use, ask := range a.open {
		if ask.id != m.ID {
			continue
		}
		if m.Answer != wire.KeyOnce {
			if a.settled == nil {
				a.settled = make(map[keyUse]bool)
			}
			a.settled[use] = m.Answer == wire.KeyRun
		}
		ask.allowed = m.Answer != wire.KeyRefuse
		delete(a.open, use)
		close(ask.done)
		return
	}
}

// close refuses every open question and every later one.
func (a *keyAsks) close() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.closed = true
	for use, ask := range a.open {
		delete(a.open, use)
		close(ask.done)
	}
}

// questionPath is the path of target for a person to read: without its
// query, of visible characters, cut at the limit.
func questionPath(target string) string {
	path, _, _ := strings.Cut(target, "?")
	path = strings.Map(func(r rune) rune {
		if r <= ' ' || r > '~' {
			return '_'
		}
		return r
	}, path)
	if path == "" {
		return "/"
	}
	return path[:min(len(path), wire.MaxKeyQuestionPath)]
}
