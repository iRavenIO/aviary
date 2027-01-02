package keeper

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const watched = `{"program":{"kind":"command","argv":["true"]},"interaction":"terminal","life":"session","settings":{"run.network.allow":["docs.example.com"]}}`

// sits is a program that runs until it is stopped, with a terminal or without one.
func sits(g *guest, s link.Start) {
	g.open(link.OutputChannel, s.ID)
	if s.Terminal == nil {
		g.open(link.ErrorChannel, s.ID)
	} else {
		g.open(link.InputChannel, s.ID)
	}
	g.send(link.Started{ID: s.ID})
}

// refuse is what av-proxy reports about a request to a host that no rule names.
func (e *end) refuse(t *testing.T, id uint64, host string, port int, reason string) {
	t.Helper()
	protocol := "https"
	if port != 443 {
		protocol = "http"
	}
	for _, m := range []pod.Message{
		pod.Exchange{ID: id, ConnectionID: id, Ts: 1, Method: "GET", Host: host, Path: "/", Decision: "blocked", Reason: reason},
		pod.Connection{ID: id, StartTs: 1, Protocol: protocol, Visibility: "inspected", Name: host, Port: port, Status: "completed"},
	} {
		if err := pod.Send(e.records, m); err != nil {
			t.Fatal(err)
		}
	}
}

// rulesSent are the set-rules that a helper got.
func (e *end) rulesSent() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	var out []string
	for _, m := range e.got {
		if m.Type == "set-rules" {
			b, _ := json.Marshal(m.Body)
			out = append(out, string(b))
		}
	}
	return out
}

func questions(t *testing.T, h *hand) []map[string]any {
	t.Helper()
	status, got := h.call(&bob, "GET", theRun+"access-requests", "", "")
	if status != 200 {
		t.Fatal(status, got)
	}
	var out []map[string]any
	list, _ := got["access_requests"].([]any)
	for _, q := range list {
		out = append(out, q.(map[string]any))
	}
	return out
}

func TestAPersonChangesTheRulesOfALiveRun(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, watched, &guest{onStart: sits}, func(c *Config) {
		change(c)
		c.ClusterPolicy = forced("house", "{run: {network: {deny: [never.example.com]}}}")
	})
	b.until(run.Running)
	for name, c := range map[string]struct {
		by         *run.Actor
		body, want string
	}{
		"nothing":               {&bob, `{"settings":{}}`, "invalid_request"},
		"a key that stays":      {&bob, `{"settings":{"run.maxMinutes":5}}`, "not_offered"},
		"one of two stays":      {&bob, `{"settings":{"run.network.mode":"blocked","run.vm.cpus":2}}`, "not_offered"},
		"no value":              {&bob, `{"settings":{"run.network.deny":null}}`, "invalid_request"},
		"a mode of the Mac":     {&bob, `{"settings":{"run.network.mode":"open"}}`, "not_offered"},
		"a rule with a problem": {&bob, `{"settings":{"run.network.allow":[5]}}`, "not_offered"},
		"the program":           {&run.Actor{Kind: "program", VouchedBy: "cluster"}, `{"settings":{"run.network.mode":"blocked"}}`, "invalid_access"},
	} {
		if status, got := core.call(c.by, "PATCH", theRun+"settings", "", c.body); codeOf(got) != c.want {
			t.Errorf("%s: %d %v", name, status, got)
		}
	}
	if sent := b.h.ends["proxy"].rulesSent(); len(sent) != 0 {
		t.Fatalf("a refused change went out: %v", sent)
	}
	status, got := core.call(&bob, "PATCH", theRun+"settings", "", `{"settings":{"run.network.allow":["new.example.com:8443"],"run.network.deny":["bad.example.com"]}}`)
	now, _ := got["settings"].(map[string]any)
	if status != 200 || len(now) != 2 {
		t.Fatal(status, got)
	}
	for _, name := range []string{"injector", "proxy"} {
		sent := b.h.ends[name].rulesSent()
		if len(sent) != 1 || !strings.Contains(sent[0], `"new.example.com"`) || strings.Contains(sent[0], "docs.example.com") || !strings.Contains(sent[0], "bad.example.com") {
			t.Errorf("%s got %v", name, sent)
		}
	}
	// A change names some keys, and the others stay as the last one left them.
	if status, got := core.call(&bob, "PATCH", theRun+"settings", "", `{"settings":{"run.network.mode":"blocked"}}`); status != 200 {
		t.Fatal(status, got)
	}
	if sent := b.h.ends["proxy"].rulesSent(); len(sent) != 2 || !strings.Contains(sent[1], `"mode":"blocked"`) || !strings.Contains(sent[1], "new.example.com") {
		t.Errorf("the proxy got %v", sent)
	}
	eventually(t, "av-netstack follows the mode", func() bool { return strings.HasSuffix(b.h.ends["netstack"].kinds(), "set-mode:blocked") })
	if text := b.core.text(); !strings.Contains(text, "Network rules changed: run.network.allow, run.network.deny") || !strings.Contains(text, bob.ID) {
		t.Errorf("the log has no record of the change: %s", text)
	}
}

// What cannot be written down is not done.
func TestAChangeWithoutItsRecord(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, watched, &guest{onStart: sits}, change)
	b.until(run.Running)
	b.h.ends["proxy"].refuse(t, 1, "new.example.com", 443, noRuleReason)
	eventually(t, "the question", func() bool { return len(questions(t, core)) == 1 })
	id := questions(t, core)[0]["id"].(string)
	over := func(now bool) {
		b.k.store.writing.Lock()
		b.k.store.closed = now
		b.k.store.writing.Unlock()
	}
	over(true)
	defer over(false)
	if status, got := core.call(&bob, "PATCH", theRun+"settings", "", `{"settings":{"run.network.mode":"blocked"}}`); status < 400 {
		t.Error(status, got)
	}
	if status, got := core.call(&bob, "POST", theRun+"access-requests/"+id+"/answer", "", `{"answer":"session"}`); status < 400 {
		t.Error(status, got)
	}
	if sent := b.h.ends["proxy"].rulesSent(); len(sent) != 0 {
		t.Errorf("it was done: %v", sent)
	}
}

func TestAHostIsAskedFor(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, watched, &guest{onStart: sits}, change)
	b.until(run.Running)
	proxy := b.h.ends["proxy"]
	proxy.refuse(t, 1, "new.example.com", 443, noRuleReason)
	proxy.refuse(t, 2, "new.example.com", 443, noRuleReason)                              // no second question
	proxy.refuse(t, 3, "docs.example.com", 443, "request outside the rule for this host") // it has its rule
	proxy.refuse(t, 4, "once.example.com", 8080, noRuleReason)
	proxy.refuse(t, 5, "no.example.com", 443, noRuleReason)
	eventually(t, "three questions", func() bool { return len(questions(t, core)) == 3 })
	ids := map[string]string{}
	for _, q := range questions(t, core) {
		ids[q["target"].(string)] = q["id"].(string)
		answers, _ := q["answers"].([]any)
		if q["kind"] != "host" || !slices.Equal(answers, []any{"deny", "once", "session"}) || q["expires_at"] == nil {
			t.Errorf("%v", q)
		}
	}
	answer := func(by *run.Actor, target, answer string) (int, map[string]any) {
		return core.call(by, "POST", theRun+"access-requests/"+ids[target]+"/answer", "", `{"answer":"`+answer+`"}`)
	}
	if status, got := answer(&run.Actor{Kind: "program", VouchedBy: "cluster"}, "new.example.com:443", "session"); codeOf(got) != "invalid_access" {
		t.Errorf("the program answered its own question: %d %v", status, got)
	}
	if status, got := answer(&bob, "new.example.com:443", "always"); codeOf(got) != "invalid_request" {
		t.Error(status, got)
	}
	if status, got := answer(&bob, "new.example.com:443", "session"); status != 200 || got["answer"] != "session" {
		t.Fatal(status, got)
	}
	ann := run.Actor{Kind: "person", ID: "ann@example.com", VouchedBy: "cluster"}
	if status, got := answer(&ann, "new.example.com:443", "session"); status != 200 {
		t.Errorf("the same answer again: %d %v", status, got)
	}
	if status, got := answer(&ann, "new.example.com:443", "deny"); codeOf(got) != "already_answered" || status != 409 {
		t.Errorf("another answer: %d %v", status, got)
	}
	if status, got := answer(&bob, "once.example.com:8080", "once"); status != 200 {
		t.Fatal(status, got)
	}
	sent := proxy.rulesSent()
	if len(sent) != 2 || !strings.Contains(sent[1], "docs.example.com") || !strings.Contains(sent[1], "new.example.com") || !strings.Contains(sent[1], `"port":8080`) {
		t.Fatalf("the proxy got %v", sent)
	}
	if status, got := answer(&bob, "no.example.com:443", "deny"); status != 200 || len(proxy.rulesSent()) != 2 {
		t.Error(status, got)
	}
	if status, got := core.call(&bob, "POST", theRun+"access-requests/req_none/answer", "", `{"answer":"deny"}`); status != 404 {
		t.Error(status, got)
	}
	if left := questions(t, core); len(left) != 0 {
		t.Errorf("still open: %v", left)
	}
	// The rule of a `once` goes when its time is over, and the rest stays.
	b.k.rules.mu.Lock()
	list := b.k.rules.request.Settings[keyAllow].([]any)
	b.k.rules.mu.Unlock()
	last := list[len(list)-1].(map[string]any)
	if err := b.k.rules.remove(t.Context(), last["id"].(string), "once.example.com"); err != nil {
		t.Fatal(err)
	}
	if sent := proxy.rulesSent(); len(sent) != 3 || strings.Contains(sent[2], "once.example.com") || !strings.Contains(sent[2], "new.example.com") {
		t.Errorf("the proxy got %v", sent)
	}
	for _, want := range []string{"Access requested: host new.example.com:443", "Access session: new.example.com:443", "Access once: once.example.com:8080", "Access deny: no.example.com:443", "Network rule removed"} {
		eventually(t, want, func() bool { return strings.Contains(b.core.text(), want) })
	}
}

func TestWhoIsNotAsked(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct{ body, policy, want string }{
		"nobody is there":             {strings.Replace(strings.Replace(watched, "terminal", "none", 1), "session", "task", 1), "", "Access denied, nobody can answer: new.example.com:443"},
		"a policy names the hosts":    {watched, "allow: {run.network.allow: {hosts: [docs.example.com]}}\n", "Access denied by a policy: new.example.com:443"},
		"a policy allows no question": {watched, "allow: {access.kinds: [root]}\n", "Access denied by a policy: new.example.com:443"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			change, core, _ := withCalls(t)
			b := newBench(t, c.body, &guest{onStart: sits}, func(k *Config) {
				change(k)
				if c.policy != "" {
					k.ClusterPolicy = document("house", c.policy)
				}
			})
			b.until(run.Running)
			b.h.ends["proxy"].refuse(t, 1, "new.example.com", 443, noRuleReason)
			eventually(t, c.want, func() bool { return strings.Contains(b.core.text(), c.want) })
			if list := questions(t, core); len(list) != 0 {
				t.Errorf("%v", list)
			}
		})
	}
}

func TestAQuestionHasItsTime(t *testing.T) {
	t.Parallel()
	change, core, _ := withCalls(t)
	b := newBench(t, strings.Replace(watched, `"settings":{`, `"settings":{"access.answerTimeoutSeconds":30,"access.answers":["once"],`, 1), &guest{onStart: sits}, change)
	b.until(run.Running)
	b.h.ends["proxy"].refuse(t, 1, "new.example.com", 443, noRuleReason)
	eventually(t, "the question", func() bool { return len(questions(t, core)) == 1 })
	a := &b.k.rules.asks
	a.mu.Lock()
	q := a.all[0]
	a.mu.Unlock()
	if wait := q.about.ExpiresAt.Sub(q.about.RaisedAt.Time); wait != 30*time.Second || !slices.Equal(q.about.Answers, []string{"deny", "once"}) {
		t.Errorf("%v %v", wait, q.about.Answers)
	}
	path := theRun + "access-requests/" + q.about.ID + "/answer"
	if status, got := core.call(&bob, "POST", path, "", `{"answer":"session"}`); codeOf(got) != "not_offered" {
		t.Error(status, got)
	}
	b.k.rules.expire(q)
	if status, got := core.call(&bob, "POST", path, "", `{"answer":"once"}`); codeOf(got) != "already_answered" {
		t.Errorf("after its time: %d %v", status, got)
	}
	eventually(t, "the record", func() bool { return strings.Contains(b.core.text(), "Access request expired: new.example.com:443") })
}
