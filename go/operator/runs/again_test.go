package runs

import (
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/record"
)

// restored is the Run as it comes back from a copy that has no status, with nothing of it left in the cluster.
func (c *cluster) restored() {
	c.t.Helper()
	run := c.run()
	run.Status = v1alpha1.RunStatus{}
	if err := c.raw.Status().Update(ctx, run); err != nil {
		c.t.Fatal(err)
	}
	for _, name := range []string{"keeper", "agent", "probe"} {
		if p := there[corev1.Pod](c, runNS, name); p != nil {
			if err := c.raw.Delete(ctx, p); err != nil {
				c.t.Fatal(err)
			}
		}
	}
	if ns := there[corev1.Namespace](c, "", runNS); ns != nil {
		if err := c.raw.Delete(ctx, ns); err != nil {
			c.t.Fatal(err)
		}
	}
}

func TestTheIDOfARunIsMadeFromTheObject(t *testing.T) {
	at := metav1.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	of := func(uid string, at metav1.Time) v1alpha1.RunID {
		t.Helper()
		id, err := runID(usualRun(func(r *v1alpha1.Run) { r.UID, r.CreationTimestamp = types.UID(uid), at }))
		if err != nil {
			t.Fatal(err)
		}
		return id
	}
	first := of(uid, at)
	// Fixed: an operator of a later version must give the same Run the same id.
	if first != "run_01MAKYR8G0YMCEDDYQDF8KW07G" || !record.IsRunID(string(first)) || of(uid, at) != first {
		t.Errorf("the id is %q", first)
	}
	other := of("0b1c2d3e-0000-4000-8000-000000000002", at)
	if other[:14] != first[:14] || other[14:] == first[14:] {
		t.Errorf("another uid: %q after %q", other, first)
	}
	for name, change := range map[string]func(*v1alpha1.Run){
		"no uid":  func(r *v1alpha1.Run) { r.UID = "" },
		"no time": func(r *v1alpha1.Run) { r.CreationTimestamp = metav1.Time{} },
	} {
		if id, err := runID(usualRun(change)); err == nil || id != "" {
			t.Errorf("%s: %q, %v", name, id, err)
		}
	}
}

func TestARunThatLostItsStatusMeetsItsOldID(t *testing.T) {
	// What the keeper tells when the core refuses it at its first word. go/keeper has the test of that.
	const refused = `{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","log":"broken","refusal":"` + intake.CodeOtherSpool + `"}`
	for name, reach := range map[string]func(*cluster){
		"preparing": func(c *cluster) { c.steps(4); c.wantState(v1alpha1.StatePreparing) },
		"running":   (*cluster).running,
		"ended": func(c *cluster) {
			c.running()
			c.kubelet("keeper", "keeper", corev1.PodSucceeded, ended(0, exited, c.now))
			c.steps(4)
			c.wantState(v1alpha1.StateCompleted)
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := usual(t)
			reach(c)
			id := c.run().Status.ID
			c.restored()
			c.now = c.now.Add(time.Hour)
			c.checked()
			c.steps(4)
			if got := c.wantState(v1alpha1.StatePreparing).Status.ID; got != id {
				t.Fatalf("the id is %q and was %q", got, id)
			}
			c.kubelet("keeper", "keeper", corev1.PodFailed, ended(5, refused, c.now))
			c.steps(4)
			run := c.wantState(v1alpha1.StateFailed)
			if run.Status.End.Reason != v1alpha1.EndNotStarted || run.Status.Failure == nil || !strings.HasSuffix(run.Status.Failure.Message, "If this run was known to the core from before, its work may have run already.") {
				t.Errorf("%+v %+v", run.Status.End, run.Status.Failure)
			}
			if there[corev1.Pod](c, runNS, "agent") != nil {
				t.Error("the machine stays")
			}
		})
	}
}

// Today's behaviour: the core was not asked, so the end does not say that the work may have run (issue 33).
func TestARunBackWithoutStatusOnAFullClusterSaysOnlyThatTheClusterIsFull(t *testing.T) {
	c := usual(t)
	c.running()
	c.restored()
	for _, n := range []string{"1", "2"} {
		ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: namespacePrefix + strings.Repeat(n, 32), Labels: map[string]string{ManagedLabel: ManagedRun}}}
		if err := c.raw.Create(ctx, ns); err != nil {
			t.Fatal(err)
		}
	}
	made := c.keepersMade()
	c.steps(4)
	run := c.wantState(v1alpha1.StateFailed)
	const full = "This cluster runs at most 2 runs at once, and as many are running."
	if run.Status.Failure == nil || run.Status.Failure.Code != "start_failed" || run.Status.Failure.Message != full {
		t.Errorf("%+v", run.Status.Failure)
	}
	if c.keepersMade() != made || there[corev1.Pod](c, runNS, "agent") != nil {
		t.Error("something was started")
	}
}

func TestARunMadeAnewUnderItsNameHasAnotherID(t *testing.T) {
	first := usual(t)
	first.steps(4)
	anew := usual(t, func(r *v1alpha1.Run) { r.UID = "0b1c2d3e-0000-4000-8000-000000000002" })
	anew.step()
	if a, b := first.run().Status.ID, anew.run().Status.ID; a == b || b == "" {
		t.Errorf("%q and %q", a, b)
	}
}

func TestARunKeepsTheIDThatItHas(t *testing.T) {
	const old = "run_01K7ZC4Q8R2M5T9V3X6Y0B1D2E"
	c := usual(t)
	run := c.run()
	run.Status.ID, run.Status.State = old, v1alpha1.StatePreparing
	if err := c.raw.Status().Update(ctx, run); err != nil {
		t.Fatal(err)
	}
	c.steps(4)
	if got := c.wantState(v1alpha1.StatePreparing).Status.ID; got != old {
		t.Errorf("the id is %q", got)
	}
}
