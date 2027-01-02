package runapi

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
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

// When the machine was lost, the last checkpoint is the result, and says so.
func TestTheLastCheckpointIsTheResultOfALostMachine(t *testing.T) {
	result := string(must(json.Marshal(run.Result{CollectedAt: run.Time{Time: time.Now()}, Complete: true, Parts: []run.ResultPart{}})))
	when := time.Date(2027, 1, 2, 3, 4, 5, 0, time.UTC)
	for name, files := range map[string]map[string]string{
		"the keeper lived":    {resultFile: result},
		"both were lost":      {},
		"the changes came":    {resultFile: result, "changes": "the end"},
		"the patch came only": {resultFile: result, "patch": "the patch"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newStand(t)
			at := "/runs/" + runA + "/result"
			k := s.keeper(runA)
			k.send(start())
			k.result(intake.CheckpointName(when), "until then")
			alice := s.client(use(runA))
			alice.wants("wrong_state", "GET", at, "") // the program still runs
			for name, content := range files {
				k.result(name, content)
			}
			k.send(end())
			_, text, _ := alice.call("GET", at, "")
			var got run.Result
			must(0, json.Unmarshal(text, &got))
			i := slices.IndexFunc(got.Parts, func(p run.ResultPart) bool { return p.Part == run.PartChanges })
			if i < 0 {
				t.Fatalf("%s", text)
			}
			want := "until then"
			if files["changes"] != "" {
				want = "the end"
			}
			if c := got.Parts[i].Checkpoint; (c != nil) != (want == "until then") || c != nil && !c.Equal(when) || got.Complete != (c == nil) || got.CollectedAt.IsZero() {
				t.Errorf("%s", text)
			}
			if status, part, _ := alice.call("GET", at+"/changes", ""); status != 200 || string(part) != want {
				t.Errorf("%d %q", status, part)
			}
		})
	}
}
