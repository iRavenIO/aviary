package inject

import (
	"encoding/base64"
	"net/http"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const (
	cloneRefs  = "files-git-refs"
	cloneFetch = "files-git-fetch"
	clonePath  = "/o/private.git"
)

func cloneRules() []wire.AllowRule {
	return []wire.AllowRule{
		{Rule: wire.Rule{ID: cloneRefs, Protocol: "http", Host: plainHost, Port: 443, Methods: []string{"GET"},
			Paths: []string{clonePath + "/info/refs"}, MaxRequestBytes: 1 << 20}},
		{Rule: wire.Rule{ID: cloneFetch, Protocol: "http", Host: plainHost, Port: 443, Methods: []string{"POST"},
			Paths: []string{clonePath + "/git-upload-pack"}, MaxRequestBytes: 1 << 20}},
	}
}

// The login of a private clone goes into the two requests of a fetch and into nothing else. ruleOpen allows every
// request here to the same host, so only the injector's own look can keep it back.
func TestTheLoginOfAClone(t *testing.T) {
	const login = "robot:" + secretMarker
	basic := base64.StdEncoding.EncodeToString([]byte(login))
	up := &upstream{answer: func(r *http.Request, _ []byte) string { // an answer that tells what it got
		body := "saw " + r.Header.Get("Authorization") + " and " + secretMarker
		return "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n" + body
	}}
	c := newCerts(t)
	up.cert = &c.good
	e := newEnv(t, up, envOptions{roots: c.roots})
	e.srv.cfg.CloneLogin = []byte(login)
	config := testConfig()
	config.CloneRules = []string{cloneRefs, cloneFetch}
	e.send(config)
	e.send(testStart(wire.ModeAllowlist))
	e.applied("one")
	ask := func(method, target, more string, host string) string {
		before := len(up.got())
		body := ""
		if method == "POST" {
			body, more = "x", more+"Content-Length: 1\r\n"
		}
		rule, slot := ruleOpen, ""
		if host == apiHost {
			rule, slot = ruleAPI, apiSlot
		}
		out := e.do(header("https", host, 443, rule, slot), method+" "+target+" HTTP/1.1\r\nHost: "+host+"\r\n"+more+"\r\n"+body)
		if status(t, out) != 200 {
			t.Fatalf("%s %s: %q", method, target, out)
		}
		if strings.Contains(out, secretMarker) || strings.Contains(out, basic) {
			t.Errorf("%s %s: the answer shows the login: %q", method, target, out)
		}
		return up.got()[before:]
	}
	const refs = clonePath + "/info/refs?service=git-upload-pack"
	if strings.Contains(ask("GET", refs, "", plainHost), basic) {
		t.Error("the login went out before the clone")
	}
	for _, r := range cloneRules() {
		e.send(r)
	}
	e.applied("two")
	for name, c := range map[string]struct {
		method, target, more, host string
		gets                       bool
	}{
		"the refs":            {"GET", refs, "", plainHost, true},
		"the fetch":           {"POST", clonePath + "/git-upload-pack", "", plainHost, true},
		"the refs for a push": {"GET", clonePath + "/info/refs?service=git-receive-pack", "", plainHost, false},
		"refs of no service":  {"GET", clonePath + "/info/refs", "", plainHost, false},
		"both services":       {"GET", refs + "&service=git-receive-pack", "", plainHost, false},
		"a push":              {"POST", clonePath + "/git-receive-pack", "", plainHost, false},
		"another repository":  {"GET", "/o/other.git/info/refs?service=git-upload-pack", "", plainHost, false},
		"the API of the host": {"GET", "/api/v4/user", "", plainHost, false},
		"the wrong method":    {"POST", clonePath + "/info/refs?service=git-upload-pack", "", plainHost, false},
		"a login of its own":  {"GET", refs, "Authorization: Basic eDp5\r\n", plainHost, false},
		"another host":        {"GET", "/v1" + refs, "", apiHost, false},
	} {
		if got := strings.Contains(ask(c.method, c.target, c.more, c.host), basic); got != c.gets {
			t.Errorf("%s: the login went out: %v", name, got)
		}
	}
	for scheme, gets := range map[string]bool{"https": true, "http": false} { // a rule has no scheme
		req := &httpcanon.Request{Method: "GET", Scheme: scheme, Host: plainHost, Port: 443, Target: refs}
		if got := e.srv.cloneSwap(e.srv.st.Load(), req) != nil; got != gets {
			t.Errorf("%s: the login goes in: %v", scheme, got)
		}
	}
	for _, id := range []string{cloneRefs, cloneFetch} {
		e.send(wire.RemoveRule{ID: id})
	}
	e.applied("three")
	if strings.Contains(ask("GET", refs, "", plainHost), basic) {
		t.Error("the login went out after the clone")
	}
	if e.srv.clone.slot.secret != nil {
		t.Error("the injector still has the login")
	}
	for _, r := range cloneRules() { // a rule that comes back brings no login
		e.send(r)
	}
	e.applied("four")
	if strings.Contains(ask("GET", refs, "", plainHost), basic) {
		t.Error("the login came back")
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}

// A rule of the policy that has the name of one of the clone does not get the login: only the keeper's own does.
func TestARuleOfThePolicyGetsNoLogin(t *testing.T) {
	e := newEnv(t, &upstream{answer: func(*http.Request, []byte) string { return "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n" }}, envOptions{})
	e.srv.cfg.CloneLogin = []byte("robot:token")
	config, start := testConfig(), testStart(wire.ModeAllowlist)
	config.CloneRules = []string{cloneRefs, cloneFetch}
	for _, r := range cloneRules() {
		start.Policy.Rules = append(start.Policy.Rules, r.Rule)
	}
	e.send(config)
	e.send(start)
	e.applied("one")
	req := &httpcanon.Request{Method: "GET", Scheme: "https", Host: plainHost, Port: 443, Target: clonePath + "/info/refs?service=git-upload-pack"}
	if e.srv.cloneSwap(e.srv.st.Load(), req) != nil {
		t.Error("a rule of the policy got the login")
	}
	// The rule of the clone is refused then. The keeper hears it at once, and the login is gone.
	e.send(cloneRules()[0])
	e.applied("two")
	if m, ok := e.recordList()[0].(wire.CloneLoginGone); !ok || m.Refused != "the id is in use" || e.srv.clone.slot.secret != nil {
		t.Errorf("%+v", m)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
}

func TestALoginThatCannotBeUsed(t *testing.T) {
	for _, login := range []string{"", "token", ":token", "robot:", "robot:a b", "robot:a\nX-More: 1", "robot:\xff"} {
		if c, err := newCloneLogin([]string{cloneRefs}, []byte(login)); err == nil {
			t.Errorf("%q: %+v", login, c.user)
		} else if len(login) > 6 && strings.Contains(err.Error(), login) {
			t.Error("the error shows the login")
		}
	}
	if c, err := newCloneLogin(nil, []byte("robot:token")); c != nil || err != nil {
		t.Errorf("a login without a clone: %v %v", c, err)
	}
}
