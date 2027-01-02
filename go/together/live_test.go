package together

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/run"
)

// watched is a run with a terminal whose program asks two hosts again and again. Only the first is on its list.
func watched(t *testing.T, settings map[string]any) *place {
	t.Helper()
	all := map[string]any{withAPerson: true, "run.network.mode": "allowlist", "run.network.allow": []string{"docs.example.com"}}
	for key, v := range settings {
		all[key] = v
	}
	p, m := beginMade(t, all, "watch", listed)
	look := p.core.shown(m.about)
	p.core.tell(strings.Replace(m.about, "{", `{"keeper_address":"`+m.session+`",`, 1))
	eventually(t, "a run that is running", func() bool { return look().State == run.Running })
	return p
}

func (p *place) said(want string) func() bool {
	return func() bool { return strings.Contains(read(p.t, p.folder+"/log/stdout"), want) }
}

// do is `aviary-run` for a call that has to go well.
func (c *theCore) do(args ...string) string {
	c.t.Helper()
	out, code := c.ask(args...)
	if code != 0 {
		c.t.Fatalf("aviary-run %v ended with %d: %s", args, code, out)
	}
	return out
}

// question waits for what the program asks for and gives its id.
func (c *theCore) question() (id string) {
	c.t.Helper()
	eventually(c.t, "a question", func() bool {
		var all struct {
			Requests []struct{ ID, Target string } `json:"access_requests"`
		}
		_ = json.Unmarshal([]byte(c.do("requests", "--json", runID)), &all)
		if len(all.Requests) != 1 || all.Requests[0].Target != listed+":443" {
			return false
		}
		id = all.Requests[0].ID
		return true
	})
	return id
}

// A person opens a host for a program that is going, closes it again, and the real gateway does both, also to a stream that
// was open.
func TestAHostIsAskedForUsedAndClosed(t *testing.T) {
	t.Parallel()
	p := watched(t, nil)
	eventually(t, "a refusal", p.said(listed+": 403 Forbidden\n"))
	id := p.core.question()
	p.core.do("answer", runID, id, "session")
	eventually(t, "an answer of the host", p.said(listed+": 404 Not Found\n"))
	eventually(t, "an open stream", p.said(listed+" stream: open\n"))
	if out, code := p.core.ask("answer", runID, id, "deny"); code == 0 || !strings.Contains(out, "another answer already") {
		t.Errorf("a second answer: %d %s", code, out)
	}
	if p.said(listed + " stream: ended")() {
		t.Error("the stream ended by itself")
	}
	p.core.do("change", "--set", `run.network.allow=["docs.example.com"]`, runID)
	eventually(t, "the end of the stream", p.said(listed+" stream: ended\n"))
	eventually(t, "a second refusal", p.said(listed+": 404 Not Found\n"+listed+" stream: open\n"+listed))
	eventually(t, "a second refusal", func() bool {
		return strings.Count(read(t, p.folder+"/log/stdout"), listed+": 403 Forbidden\n") == 2
	})
	p.core.do("stop", runID)
	p.keeper.ends()
	steps, changed := "", 0
	for _, e := range p.records() {
		if e.Attrs["note"] == "access-request" && e.Attrs["target"] == listed+":443" {
			steps += e.Attrs["step"].(string) + " "
		}
		if e.Attrs["note"] == "control" {
			changed++
		}
	}
	if !strings.HasPrefix(steps, "raised answered ") || changed != 1 {
		t.Errorf("the log says %q and %d changes", steps, changed)
	}
	p.clean()
}

// What a company's rules forbid nobody opens: no question, no change.
func TestAPolicyHoldsInALiveRun(t *testing.T) {
	t.Parallel()
	p := watched(t, map[string]any{policyOfTheServer: "schema: 1\nkind: Policy\nid: acme\nversion: 1\nforce: {run: {network: {deny: [" + listed + "]}}}\n"})
	eventually(t, "a refusal", p.said(listed+": 403 Forbidden\n"))
	if out := p.core.do("requests", runID); !strings.Contains(out, "asks for nothing") {
		t.Errorf("a closed host is a question: %s", out)
	}
	p.core.do("change", "--set", `run.network.allow=["`+listed+`"]`, runID) // it may stand there, and the closed list wins
	if out := p.core.do("change", "--set", `run.network.deny=["other.example.com"]`, runID); !strings.Contains(out, listed) {
		t.Errorf("the closed host is open: %s", out)
	}
	if p.said(listed + ": 404")() {
		t.Error("the host answered")
	}
	p.core.do("stop", runID)
	p.keeper.ends()
}
