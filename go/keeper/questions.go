package keeper

import (
	"cmp"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/policy"
	"github.com/iRavenIO/aviary/go/run"
)

// A question is raised when the gateway turned a request away because no rule names its host. The first answer of a person
// holds, and no answer is a denial. The limits are those of the daemon on a Mac (AccessRequests.swift).

const (
	answerDeny    = "deny"
	answerOnce    = "once"
	answerSession = "session"

	// onceFor is how long the rule of a `once` holds.
	onceFor = 10 * time.Minute
	// removeAgain is the wait before another try to take such a rule out.
	removeAgain = 10 * time.Second
	// askWindow is how long a host is not asked for again, and mostAsked how many questions are raised in it.
	askWindow = time.Minute
	mostAsked = 30
	mostOpen  = 20
	// mostKept is how many questions that are over are remembered, for an answer that comes late.
	mostKept = 100
	// mostWaiting is how many connections with a refusal are remembered until they tell their port.
	mostWaiting = 1024

	noRuleReason = "no rule matches" // of av-proxy
	noAnswerer   = "no-answerer"     // as on a Mac
)

// askRules is what the policies say about questions.
type askRules struct {
	host    bool     // a host may be asked for
	ssh     bool     // a signature with the SSH key of the person may be asked for
	answers []string // beside deny
	wait    time.Duration
	list    []any // the allow list of the start, which can be that of a policy
}

// askRulesOf reads the three keys out of a fold. A key that nobody set has its value of the contract, as far as the policy
// allows it.
func askRulesOf(p *policy.Policy, set map[string]policy.Value) askRules {
	may := func(key, word string) bool {
		if v, there := set[key]; there && !slices.ContainsFunc(v.Items(), func(e policy.Value) bool { t, _ := e.Text(); return t == word }) {
			return false
		}
		one, err := tree(map[string]any{key: []any{word}})
		names := strings.Split(key, ".")
		return err == nil && p.MaySet(policy.KeyPath(names...), one.Get(names[0]).Get(names[1])) == nil
	}
	q := askRules{host: may(keyKinds, "host"), ssh: may(keyKinds, "ssh")}
	for _, a := range []string{answerOnce, answerSession} {
		if may(keyAnswers, a) {
			q.answers = append(q.answers, a)
		}
	}
	seconds := 120.0
	if n, is := set[keyAnswerWait].Number(); is {
		seconds = n
	} else {
		for _, l := range p.Limits() {
			if _, most, _ := l.Range(); l.Key() == keyAnswerWait && most != nil {
				seconds = min(seconds, *most)
			}
		}
	}
	q.wait = time.Duration(seconds * float64(time.Second))
	if text, err := set[keyAllow].MarshalJSON(); err == nil {
		_ = json.Unmarshal(text, &q.list) // a list went in
	}
	return q
}

type question struct {
	about  run.AccessRequest
	host   string
	port   int
	answer string // empty while it is open
	taken  bool   // somebody's answer is being carried out
	late   *time.Timer
}

// asks are the questions of a run. mu is never held while something waits.
type asks struct {
	mu      sync.Mutex
	rules   askRules
	all     []*question
	seen    map[string]time.Time // when a target was asked for last
	denied  map[string]bool      // by a person: not asked for again
	raised  []time.Time
	dropped time.Time
	waiting map[uint64][]string // the refused hosts of a connection
	order   []uint64
	over    bool
	timers  []*time.Timer
	since   time.Time // the line of the run is broken since then, and the time of the questions stands still; or zero
}

func (a *asks) init() {
	a.seen, a.denied, a.waiting = map[string]time.Time{}, map[string]bool{}, map[uint64][]string{}
}

// end stops every timer.
func (a *asks) end() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.over = true
	for _, t := range a.timers {
		t.Stop()
	}
	for _, q := range a.all {
		q.late.Stop()
	}
}

// after runs f later, unless the run is over by then. The caller holds mu.
func (a *asks) after(d time.Duration, f func()) {
	if !a.over {
		a.timers = append(a.timers, time.AfterFunc(d, f))
	}
}

// saw looks at a record of a helper for a request that was turned away only because no rule names its host. The port is in
// the record of the connection, which comes after it.
func (r *rules) saw(helper string, m pod.Message) {
	if helper != "proxy" {
		return
	}
	switch v := m.(type) {
	case pod.Exchange:
		if v.Decision != "blocked" || v.Reason != noRuleReason || v.Host == "" {
			return
		}
		a := &r.asks
		a.mu.Lock()
		defer a.mu.Unlock()
		hosts, known := a.waiting[v.ConnectionID]
		if !known {
			if len(a.order) >= mostWaiting {
				delete(a.waiting, a.order[0])
				a.order = a.order[1:]
			}
			a.order = append(a.order, v.ConnectionID)
		}
		if len(hosts) < 4 && !slices.Contains(hosts, v.Host) {
			a.waiting[v.ConnectionID] = append(hosts, v.Host)
		}
	case pod.Connection:
		a := &r.asks
		a.mu.Lock()
		hosts := a.waiting[v.ID]
		if hosts != nil {
			delete(a.waiting, v.ID)
			a.order = slices.DeleteFunc(a.order, func(id uint64) bool { return id == v.ID })
		}
		a.mu.Unlock()
		for _, host := range hosts {
			if v.Port > 0 && (v.Protocol == "http" || v.Protocol == "https") {
				r.raise(strings.ToLower(host), v.Port)
			}
		}
	}
}

// plainHost says whether a rule for exactly this host can be written.
func plainHost(h string) bool {
	return len(h) <= 253 && strings.Contains(h, ".") && !strings.HasPrefix(h, ".") && !strings.HasSuffix(h, ".") && !strings.Contains(h, "..") &&
		!strings.ContainsFunc(h, func(c rune) bool { return (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' && c != '.' }) &&
		strings.ContainsFunc(h[strings.LastIndex(h, ".")+1:], func(c rune) bool { return c >= 'a' && c <= 'z' })
}

// names says whether a rule is for this host and port already.
func names(rule pod.Rule, host string, port int) bool {
	base, star := strings.CutPrefix(rule.Host, "*.")
	return (rule.Port == 0 || rule.Port == port) && (!star && host == base || star && strings.HasSuffix(host, "."+base))
}

// ruleFor allows exactly this host on exactly this port.
func ruleFor(host string, port int) map[string]any {
	return map[string]any{"id": "access-" + short12(), "host": host, "port": port}
}

func short12() string {
	var b [6]byte
	_, _ = rand.Read(b[:]) // it does not fail
	return hex.EncodeToString(b[:])
}

// raise makes a question of a refusal, or the record that there is none.
func (r *rules) raise(host string, port int) {
	target := fmt.Sprintf("%s:%d", host, port)
	r.mu.Lock()
	mode, _ := r.force.Settings[keyMode].(string)
	list, _ := r.force.Settings[keyAllow].([]pod.Rule)
	deny, _ := r.force.Settings[keyDeny].([]string)
	r.mu.Unlock()
	if mode != pod.ModeAllowlist || !plainHost(host) || slices.ContainsFunc(deny, func(d string) bool { return denies(d, host) }) ||
		slices.ContainsFunc(list, func(x pod.Rule) bool { return names(x, host, port) }) {
		return // no answer could let it through, or a rule does by now
	}
	now := time.Now()
	a := &r.asks
	a.mu.Lock()
	if last, there := a.seen[target]; a.over || a.denied[target] || there && now.Sub(last) < askWindow ||
		slices.ContainsFunc(a.all, func(q *question) bool { return q.answer == "" && q.about.Target == target }) {
		a.mu.Unlock()
		return
	}
	a.raised = slices.DeleteFunc(a.raised, func(t time.Time) bool { return now.Sub(t) >= askWindow })
	open := 0
	for _, q := range a.all {
		if q.answer == "" {
			open++
		}
	}
	id, rules := "req_"+short12()+short12(), a.rules
	about := run.AccessRequest{ID: id, Kind: "host", Target: target, RaisedAt: run.Time{Time: now.UTC().Truncate(time.Millisecond)},
		ExpiresAt: run.Time{Time: now.Add(rules.wait).UTC().Truncate(time.Millisecond)}, Answers: append([]string{answerDeny}, rules.answers...)}
	if len(a.raised) >= mostAsked || open >= mostOpen {
		tell := now.Sub(a.dropped) >= askWindow
		if tell {
			a.dropped = now
		}
		a.mu.Unlock()
		if tell {
			r.note(about, "dropped", "", nil, nil)
		}
		return
	}
	a.raised = append(a.raised, now)
	for t, last := range a.seen { // no more than mostAsked are younger
		if now.Sub(last) >= askWindow {
			delete(a.seen, t)
		}
	}
	a.seen[target] = now
	a.mu.Unlock()

	// What a policy does not allow is no question for anybody.
	_, _, err := r.with(r.allowed(ruleFor(host, port)))
	byPolicy := map[string]any(nil)
	if e := (*run.Error)(nil); asRun(err, &e) && e.Code == run.PolicyRefused {
		id, _ := e.Details["policy"].(string)
		byPolicy = map[string]any{"policy": cmp.Or(id, "policy")}
	} else if err != nil {
		return
	}
	if !rules.host || len(rules.answers) == 0 {
		byPolicy = map[string]any{"policy": "access"}
	}
	r.note(about, "raised", "", &run.Actor{Kind: "program", VouchedBy: "cluster"}, nil)
	switch {
	case byPolicy != nil:
		r.note(about, "answered", answerDeny, nil, byPolicy)
		return
	case r.k.cfg.Request.Interaction != run.InteractionTerminal:
		r.note(about, "answered", answerDeny, nil, map[string]any{"reason": noAnswerer})
		return
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.over {
		return
	}
	q := &question{about: about, host: host, port: port}
	q.late = time.AfterFunc(time.Until(about.ExpiresAt.Time), func() { r.expire(q) })
	if !a.since.IsZero() {
		q.late.Stop()
	}
	a.all = append(a.all, q)
	if at := slices.IndexFunc(a.all, func(o *question) bool { return o.answer != "" }); len(a.all) > mostKept+mostOpen && at >= 0 {
		a.all = slices.Delete(a.all, at, at+1)
	}
}

// recordOf is the record of one step of a question, in the words of the daemon on a Mac.
func recordOf(q run.AccessRequest, step, answer string, by *run.Actor, more map[string]any) run.Record {
	attrs := map[string]any{"note": "access-request", "requestId": q.ID, "kind": q.Kind, "target": q.Target, "source": "gateway", "step": step}
	if answer != "" {
		attrs["answer"] = answer
	}
	for k, v := range more {
		attrs[k] = v
	}
	summary := map[string]string{"raised": "Access requested: " + q.Kind + " ", "expired": "Access request expired: ", "dropped": "Access request dropped: ", "answered": "Access " + answer + ": "}[step]
	switch {
	case more["reason"] == noAnswerer:
		summary = "Access denied, nobody can answer: "
	case more["policy"] != nil:
		summary = "Access denied by a policy: "
	}
	return run.Record{Time: time.Now(), Kind: "system", Outcome: outcomeOK, Summary: summary + q.Target, Actor: by, Attrs: attrs}
}

// note writes what has happened by itself. Nothing waits for it.
func (r *rules) note(q run.AccessRequest, step, answer string, by *run.Actor, more map[string]any) {
	r.k.store.observe(savedOf(recordOf(q, step, answer, by, more)))
}

// expire ends a question that nobody answered in its time.
func (r *rules) expire(q *question) {
	a := &r.asks
	a.mu.Lock()
	if a.over || q.taken || q.answer != "" || !a.since.IsZero() {
		a.mu.Unlock()
		return
	}
	q.answer = answerDeny
	a.mu.Unlock()
	r.note(q.about, "expired", "", nil, nil)
}

// open gives the questions that wait for an answer.
func (r *rules) open() []run.AccessRequest {
	r.asks.mu.Lock()
	defer r.asks.mu.Unlock()
	out, now := []run.AccessRequest{}, time.Now()
	for _, q := range r.asks.all {
		if q.answer == "" {
			about := q.about
			about.ExpiresAt = r.asks.endOf(q, now)
			out = append(out, about)
		}
	}
	return out
}

// answer carries out the answer of a person. It is in force when this returns.
func (r *rules) answer(ctx context.Context, by run.Actor, id, answer string) error {
	if answer != answerDeny && answer != answerOnce && answer != answerSession {
		return bad("There is no such answer.")
	}
	if err := r.hold(ctx); err != nil {
		return err
	}
	defer r.release()
	a := &r.asks
	a.mu.Lock()
	at := slices.IndexFunc(a.all, func(q *question) bool { return q.about.ID == id })
	if at < 0 {
		a.mu.Unlock()
		return missing("question")
	}
	q := a.all[at]
	switch {
	case q.answer == answer:
		a.mu.Unlock()
		return nil
	case q.answer != "":
		defer a.mu.Unlock()
		return &run.Error{Code: run.AlreadyAnswered, Message: "The question has another answer already.", Details: map[string]any{"answer": q.answer}}
	case !slices.Contains(q.about.Answers, answer):
		a.mu.Unlock()
		return &run.Error{Code: run.NotOffered, Message: "This question does not take this answer.", Details: map[string]any{"member": "answer", "reason": "A policy does not allow it."}}
	}
	q.taken = true
	a.mu.Unlock()
	rule, err := r.decide(ctx, by, q, answer)
	a.mu.Lock()
	q.taken = false
	if err != nil {
		over := !time.Now().Before(q.about.ExpiresAt.Time)
		a.mu.Unlock()
		if over { // its time was over meanwhile
			r.expire(q)
		}
		return err
	}
	defer a.mu.Unlock()
	q.answer = answer
	q.late.Stop()
	switch answer {
	case answerDeny:
		a.denied[q.about.Target] = true
	case answerOnce:
		r.removeLater(rule, q.host, onceFor)
	}
	return nil
}

// decide writes the answer down and opens the host. What cannot be written does not happen.
func (r *rules) decide(ctx context.Context, by run.Actor, q *question, answer string) (rule string, err error) {
	if err := r.running(); err != nil {
		return "", err
	}
	if answer == answerDeny {
		if r.k.store.Record(ctx, recordOf(q.about, "answered", answer, &by, nil)) != nil {
			return "", errNotRecorded
		}
		return "", nil
	}
	added := ruleFor(q.host, q.port)
	rule, _ = added["id"].(string)
	request, terms, err := r.with(r.allowed(added))
	if err != nil {
		return "", err
	}
	if r.k.store.Record(ctx, recordOf(q.about, "answered", answer, &by, map[string]any{"ruleId": rule})) != nil {
		return "", errNotRecorded
	}
	return rule, r.carry(ctx, request, terms)
}

// removeLater takes the rule of a `once` out when its time is over, and tries again until it is out or the run is over.
// The caller holds mu of the questions.
func (r *rules) removeLater(rule, host string, in time.Duration) {
	r.asks.after(in, func() {
		ctx, cancel := context.WithTimeout(context.Background(), ruleWait)
		defer cancel()
		if r.remove(ctx, rule, host) != nil {
			r.asks.mu.Lock()
			defer r.asks.mu.Unlock()
			r.removeLater(rule, host, removeAgain)
		}
	})
}

func asRun(err error, to **run.Error) bool { return errors.As(err, to) }
