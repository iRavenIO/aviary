package runapi

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/run"
)

func TestTheCreatorRemovesTheResults(t *testing.T) {
	s := newStand(t)
	result := string(must(json.Marshal(run.Result{CollectedAt: run.Time{Time: time.Now()}, Parts: []run.ResultPart{}})))
	at := "/runs/" + runA
	k := s.keeper(runA)
	k.send(start())
	k.result("result.json", result)
	alice, other, root := s.client(use(runA)), use(runA), remove(runA)
	other.By, root.By = "mallory", "root"
	alice.wants("wrong_state", "POST", at+"/result/remove", "{}")
	k.send(end())
	mallory := s.client(other)
	mallory.wants("", "GET", at+"/result", "")
	mallory.wants("forbidden", "POST", at+"/result/remove", "{}")
	s.client(ended(runA, "mallory")).wants("run_not_found", "POST", at+"/result/remove", "{}")
	s.client(use(runB)).wants("run_not_found", "POST", at+"/result/remove", "{}")
	for _, body := range []string{"", "[]", `{"reason":"mine"}`} {
		alice.wants("invalid_request", "POST", at+"/result/remove", body)
	}
	status, first, _ := alice.call("POST", at+"/result/remove", "{}")
	if status != 200 || !strings.Contains(string(first), `"by":"creator"`) || !strings.Contains(string(first), `"files":1`) {
		t.Fatalf("%d %s", status, first)
	}
	var said, again struct {
		At string `json:"removed_at"`
		By string `json:"by"`
	}
	must(0, json.Unmarshal(first, &said))
	// Whoever holds the other right finds it done, and by whose right.
	_, second, _ := s.client(root).call("POST", at+"/result/remove", "{}")
	if must(0, json.Unmarshal(second, &again)); again != said || !strings.Contains(string(second), `"files":0`) {
		t.Errorf("%s", second)
	}
	status, text, code := mallory.call("GET", at+"/result", "")
	if status != 410 || code != "content_expired" || !strings.Contains(string(text), `"reason":"removed"`) || !strings.Contains(string(text), said.At) {
		t.Errorf("%d %s", status, text)
	}
	var verdict run.Verdict
	_, text, _ = alice.call("GET", at+"/verify", "")
	if must(0, json.Unmarshal(text, &verdict)); !verdict.Valid || verdict.ResultsRemoved == nil || verdict.ResultsRemoved.By != "creator" {
		t.Errorf("%s", text)
	}
	alice.wants("", "GET", at+"/events", "")
}

func TestTheRightToDeleteRemovesResultsToo(t *testing.T) {
	s := newStand(t)
	k := s.keeper(runD) // nobody knows who made it
	k.send(start())
	k.result("result.json", "{}")
	k.send(end())
	nobody := use(runD)
	nobody.By = ""
	s.client(nobody).wants("forbidden", "POST", "/runs/"+runD+"/result/remove", "{}")
	if status, text, _ := s.client(remove(runD)).call("POST", "/runs/"+runD+"/result/remove", "{}"); status != 200 || !strings.Contains(string(text), `"by":"deleterecords"`) {
		t.Errorf("%d %s", status, text)
	}
}
