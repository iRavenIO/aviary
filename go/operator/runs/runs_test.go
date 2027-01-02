package runs

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	admissionv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	contract "github.com/iRavenIO/aviary/go/run"
)

const someDigest = "sha384:001122334455667700112233445566770011223344556677001122334455667700112233445566770011223344556677"

func TestALifeFromTheRequestToItsRemoval(t *testing.T) {
	c := usual(t, func(r *v1alpha1.Run) { r.Spec.RequestDigest = someDigest })
	c.running()
	run := c.run()
	if !regexp.MustCompile(`^run_[0-7][0-9A-HJKMNP-TV-Z]{25}$`).MatchString(string(run.Status.ID)) {
		t.Errorf("no id of a run: %q", run.Status.ID)
	}
	if run.Status.Namespace != runNS || run.Status.Level != v1alpha1.LevelVM || run.Status.Image.Digest != "sha256:"+strings.Repeat("c", 64) || run.Status.Keeper.Number != 1 {
		t.Errorf("status: %+v", run.Status)
	}
	// The closing rules have to be there before the first pod.
	made := func(word string) int {
		return slices.IndexFunc(c.calls, func(s string) bool { return s == word })
	}
	for _, name := range []string{"closed", "machine", "probe", "keeper"} {
		if i, pod := made("create networkpolicies "+runNS+"/"+name), made("create pods "+runNS+"/keeper"); i < 0 || i > pod {
			t.Errorf("the rule %s came after the pod: %d %d", name, i, pod)
		}
	}
	var about struct {
		ID, UID   string
		CreatedBy string `json:"created_by"`
		CreatedAt string `json:"created_at"`
		Request   string `json:"request_digest"`
		Keeper    int32
		KeeperKey string `json:"keeper_key"`
		Run       contract.Run
	}
	if err := json.Unmarshal([]byte(there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]), &about); err != nil {
		t.Fatal(err)
	}
	if about.ID != string(run.Status.ID) || about.CreatedBy != "ann" || about.Request != someDigest || about.Keeper != 1 || about.KeeperKey != string(run.Status.Keeper.Key) || about.KeeperKey == "" || about.CreatedAt != "2026-12-24T12:00:00Z" {
		t.Errorf("the core is told %+v", about)
	}
	if r := about.Run; r.ID != about.ID || r.State != contract.Running || r.StartedAt.IsZero() || r.CreatedBy != (contract.Actor{Kind: "person", ID: "ann", VouchedBy: "cluster"}) ||
		r.Level != "vm" || r.Image == nil || len(r.Program.Argv) == 0 || r.CreatedAt.IsZero() || r.StateSince.IsZero() || r.End != nil {
		t.Errorf("the core shows %+v", r)
	}

	c.kubelet("keeper", "keeper", corev1.PodSucceeded, ended(0, `{"state":"completed","end":{"reason":"exited","exit_status":3},"log":"whole"}`, c.now))
	c.step()
	run = c.wantState(v1alpha1.StateCompleted)
	if *run.Status.End.ExitStatus != 3 || run.Status.EndedAt == nil {
		t.Errorf("end: %+v", run.Status)
	}
	c.steps(2) // the pods, then the namespace
	if err := json.Unmarshal([]byte(there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]), &about); err != nil {
		t.Fatal(err)
	}
	if r := about.Run; r.State != contract.Completed || r.End == nil || r.End.Reason != contract.EndExited || *r.End.ExitStatus != 3 || r.EndedAt.IsZero() {
		t.Errorf("the core shows %+v", r)
	}
	if there[corev1.Namespace](c, "", runNS) != nil {
		t.Error("the namespace is still there")
	}
	c.now = c.now.Add(23 * time.Hour)
	c.step()
	c.wantState(v1alpha1.StateCompleted)
	c.now = c.now.Add(time.Hour)
	c.steps(2)
	if there[v1alpha1.Run](c, "team", "r") != nil || there[corev1.ConfigMap](c, system, "run-"+uid) != nil {
		t.Error("something is left after a day")
	}
}

// A ConfigMap that is too large is not written, and then nobody could take a key away from the core.
func TestALongCommandIsNotShown(t *testing.T) {
	c := usual(t)
	run := c.run()
	run.Status.ID, run.Spec.Program.Argv = "run_01K7ZC4Q8R2M5T9V3X6Y0B1D2E", []v1alpha1.Argument{"echo", v1alpha1.Argument(strings.Repeat("<", 131072))}
	if about := AboutRun(run); len(about) > mostShown || !strings.Contains(about, "too long to show") {
		t.Errorf("%d bytes", len(about))
	}
	run.Spec.Program.Argv = run.Spec.Program.Argv[:1]
	if about := AboutRun(run); !strings.Contains(about, `"argv":["echo"]`) {
		t.Error(about)
	}
}

// lose makes the keeper vanish as a drained node does it: its pod is deleted and gone.
func (c *cluster) lose() {
	c.t.Helper()
	if err := c.raw.Delete(ctx, there[corev1.Pod](c, runNS, "keeper")); err != nil {
		c.t.Fatal(err)
	}
}

// node changes what is known of the one node, or removes it.
func (c *cluster) node(ready corev1.ConditionStatus) {
	c.t.Helper()
	n := there[corev1.Node](c, "", "n1")
	if ready == "" {
		if err := c.raw.Delete(ctx, n); err != nil {
			c.t.Fatal(err)
		}
		return
	}
	n.Status.Conditions = []corev1.NodeCondition{{Type: corev1.NodeReady, Status: ready}}
	if err := c.raw.Status().Update(ctx, n); err != nil {
		c.t.Fatal(err)
	}
}

func (c *cluster) keepersMade() (n int) {
	for _, call := range c.calls {
		if call == "create pods "+runNS+"/keeper" {
			n++
		}
	}
	return n
}

// A keeper that dies is followed by one that only collects and writes the end.
func TestAKeeperDies(t *testing.T) {
	for name, die := range map[string]func(*cluster){
		"no word": func(c *cluster) { c.kubelet("keeper", "keeper", corev1.PodFailed, ended(137, "", c.now)) },
		"no message that can be read": func(c *cluster) {
			c.kubelet("keeper", "keeper", corev1.PodFailed, ended(0, exited+" and more", c.now))
		},
		"a helper still runs": func(c *cluster) { c.kubelet("keeper", "keeper", corev1.PodRunning, ended(137, "", c.now)) },
		"gone":                (*cluster).lose,
	} {
		c := usual(t)
		c.running()
		first, was := c.told()
		firstKey := c.run().Status.Keeper.Key
		die(c)
		c.steps(3)
		c.wantState(v1alpha1.StateRunning)
		pod, now := there[corev1.Pod](c, runNS, "keeper"), c.run().Status.Keeper
		if pod == nil || now.Number != 2 || now.Key == firstKey {
			t.Fatalf("%s: %+v", name, now)
		}
		file, own := c.told()
		if file.Number != 2 || file.Link.Guest != first.Link.Guest || file.Walls.Probe != first.Walls.Probe || !bytes.Equal(own.Data["tls.key"], was.Data["tls.key"]) ||
			bytes.Equal(own.Data["core.key"], was.Data["core.key"]) || string(now.Key) != "sha384:"+pinOf(t, own.Data["core.crt"], own.Data["core.key"]) {
			t.Errorf("%s: the next keeper is told %+v", name, file)
		}
		if about := there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]; !strings.Contains(about, `"keeper":2,"keeper_key":"`+string(now.Key)+`"`) {
			t.Errorf("%s: the core is told %s", name, about)
		}
		only := pod.Spec.Containers[0]
		if len(pod.Spec.Containers) != 1 || only.Name != "keeper" || only.StartupProbe != nil || len(only.VolumeMounts) != 3 || len(pod.Spec.Volumes) != 3 ||
			*pod.Spec.ActiveDeadlineSeconds != 3600 || !*pod.Spec.SecurityContext.RunAsNonRoot || *only.SecurityContext.AllowPrivilegeEscalation {
			t.Errorf("%s: %+v", name, pod.Spec)
		}
		c.kubelet("keeper", "keeper", corev1.PodFailed, ended(4, `{"state":"interrupted","end":{"reason":"keeper_lost"},"log":"whole"}`, c.now))
		c.step()
		if run := c.wantState(v1alpha1.StateInterrupted); run.Status.End.Reason != v1alpha1.EndKeeperLost {
			t.Errorf("%s: %+v", name, run.Status.End)
		}
		c.steps(5)
		if c.keepersMade() != 2 || there[corev1.Namespace](c, "", runNS) != nil {
			t.Errorf("%s: %d keepers were made", name, c.keepersMade())
		}

		// Before the program could start it is a run that did not start.
		c = usual(t)
		c.steps(4)
		die(c)
		c.steps(2)
		if run := c.wantState(v1alpha1.StateFailed); run.Status.End.Reason != v1alpha1.EndNotStarted || run.Status.Failure.Code != "start_failed" || c.keepersMade() != 1 {
			t.Errorf("%s: %+v", name, run.Status)
		}
	}
}

func TestLaterKeepersHaveAnEnd(t *testing.T) {
	c := usual(t)
	c.running()
	for n := int32(2); n <= mostKeepers; n++ {
		c.lose()
		c.steps(2)
		if got := c.run().Status.Keeper.Number; got != n {
			t.Fatalf("keeper %d, wanted %d", got, n)
		}
		// One that could not begin says nothing about the run.
		c.kubelet("keeper", "keeper", corev1.PodFailed, ended(1, `{"fault":"the run cannot be set up"}`, c.now))
		c.step()
		if n < mostKeepers {
			c.wantState(v1alpha1.StateRunning)
			c.steps(1)
			if there[corev1.Pod](c, runNS, "keeper") == nil {
				t.Fatal("no next keeper")
			}
			break
		}
	}
	c.lose()
	c.steps(2)
	if run := c.wantState(v1alpha1.StateInterrupted); run.Status.End.Reason != v1alpha1.EndKeeperLost || c.keepersMade() != mostKeepers {
		t.Errorf("%d keepers, %+v", c.keepersMade(), run.Status.End)
	}

	// Without the machine there is nothing to collect.
	c = usual(t)
	c.running()
	if err := c.raw.Delete(ctx, there[corev1.Pod](c, runNS, "agent")); err != nil {
		t.Fatal(err)
	}
	c.lose()
	c.steps(2)
	if c.wantState(v1alpha1.StateInterrupted); c.keepersMade() != 1 {
		t.Error("a keeper for a machine that is gone")
	}
}

// onNodes makes a run below the level vm whose two pods exist, and puts them on nodes. An empty name is a pod that waits.
func onNodes(t *testing.T, shared bool, keeper, agent string) *cluster {
	t.Helper()
	c := usual(t)
	if shared {
		p := there[v1alpha1.ClusterPolicy](c, "", v1alpha1.ClusterPolicyName)
		p.Spec.SharedNode = true
		if err := c.raw.Update(ctx, p); err != nil {
			t.Fatal(err)
		}
	}
	c.steps(4)
	below := c.run()
	below.Status.Level = v1alpha1.LevelContainer
	if err := c.raw.Status().Update(ctx, below); err != nil {
		t.Fatal(err)
	}
	for name, node := range map[string]string{"keeper": keeper, "agent": agent} {
		pod := there[corev1.Pod](c, runNS, name)
		pod.Spec.NodeName = node
		if err := c.raw.Update(ctx, pod); err != nil {
			t.Fatal(err)
		}
	}
	return c
}

// noPolicy takes the ClusterPolicy away, or says that no node is shared any more.
func (c *cluster) noPolicy(gone bool) {
	c.t.Helper()
	p := there[v1alpha1.ClusterPolicy](c, "", v1alpha1.ClusterPolicyName)
	var err error
	if p.Spec.SharedNode = false; gone {
		err = c.raw.Delete(ctx, p)
	} else {
		err = c.raw.Update(ctx, p)
	}
	if err != nil {
		c.t.Fatal(err)
	}
}

// Below the level vm the two pods need two nodes, whatever the probe says about where it stands.
func TestAMachineOnTheNodeOfItsKeeper(t *testing.T) {
	for _, n := range []struct {
		keeper, agent string
		ends          bool
	}{{"n1", "n1", true}, {"", "n2", false}, {"n2", "", false}, {"n1", "n2", false}} {
		c := onNodes(t, false, n.keeper, n.agent)
		c.steps(3)
		if ended := c.run().Status.State != v1alpha1.StatePreparing; ended != n.ends {
			t.Errorf("keeper on %q, machine on %q: %s", n.keeper, n.agent, c.run().Status.State)
		}
	}
}

func (c *cluster) begins() {
	c.kubelet("keeper", "keeper", corev1.PodRunning, running())
	c.kubelet("agent", "agent", corev1.PodRunning, running())
	c.steps(3)
}

// The next keeper of a run that began has no node at first, and may later stand beside the machine.
func TestALaterKeeperBesideTheMachine(t *testing.T) {
	c := onNodes(t, false, "n2", "n1")
	c.begins()
	c.wantState(v1alpha1.StateRunning)
	c.lose()
	c.steps(3)
	c.wantState(v1alpha1.StateRunning)
	pod := there[corev1.Pod](c, runNS, "keeper")
	if pod == nil || pod.Spec.NodeName != "" || c.run().Status.Keeper.Number != 2 {
		t.Fatalf("%+v", c.run().Status.Keeper)
	}
	pod.Spec.NodeName = "n1"
	if err := c.raw.Update(ctx, pod); err != nil {
		t.Fatal(err)
	}
	c.steps(3)
	c.wantState(v1alpha1.StateRunning)
}

// A later keeper may stand on the one node of the machine, as the first one did, whatever the cluster says today.
func TestALaterKeeperOnTheOnlyNode(t *testing.T) {
	for _, gone := range []bool{false, true} {
		c := onNodes(t, true, "n1", "n1")
		agent := there[corev1.Pod](c, runNS, "agent")
		if agent.Annotations[sharedNodeAnnotation] != "true" {
			t.Fatalf("the machine does not keep it: %v", agent.Annotations)
		}
		c.begins()
		c.noPolicy(gone)
		c.lose()
		c.steps(3)
		pod := there[corev1.Pod](c, runNS, "keeper")
		if pod == nil || c.run().Status.Keeper.Number != 2 || pod.Spec.Affinity != nil {
			t.Errorf("policy gone %v: %+v %+v", gone, c.run().Status.Keeper, pod)
		}
	}
}

// What the cluster allowed when the run started holds for it, though the ClusterPolicy changes or goes.
func TestASharedNodeAsItWasAtTheStart(t *testing.T) {
	for _, gone := range []bool{false, true} {
		c := onNodes(t, true, "n1", "n1")
		c.begins()
		c.wantState(v1alpha1.StateRunning)
		c.noPolicy(gone)
		c.steps(3)
		c.wantState(v1alpha1.StateRunning)
		// Before the program starts, too. The machine exists, so a missing policy refuses nothing.
		c = onNodes(t, true, "n1", "n1")
		c.noPolicy(gone)
		c.steps(3)
		c.wantState(v1alpha1.StatePreparing)
	}
}

// Nobody knows what a silent node still runs.
func TestAKeeperOnASilentNode(t *testing.T) {
	silent := func(what func(*cluster)) *cluster {
		c := usual(t)
		c.steps(4)
		pod := there[corev1.Pod](c, runNS, "keeper")
		pod.Spec.NodeName = "n1"
		if err := c.raw.Update(ctx, pod); err != nil {
			t.Fatal(err)
		}
		c.kubelet("keeper", "keeper", corev1.PodRunning, running())
		c.kubelet("agent", "agent", corev1.PodRunning, running())
		c.step()
		if c.run().Status.Keeper.Node != "n1" {
			t.Fatalf("%+v", c.run().Status.Keeper)
		}
		c.node(corev1.ConditionUnknown)
		what(c)
		c.steps(3)
		why := apimeta.FindStatusCondition(c.run().Status.Conditions, v1alpha1.KeeperAnswers)
		if c.wantState(v1alpha1.StateRunning); c.keepersMade() != 1 || why == nil || why.Status != metav1.ConditionFalse || !strings.Contains(why.Message, "n1") {
			t.Fatalf("%d keepers, %+v", c.keepersMade(), why)
		}
		return c
	}
	for name, back := range map[string]func(*cluster){
		"it answers": func(c *cluster) { c.node(corev1.ConditionTrue) }, "it was removed": func(c *cluster) { c.node("") },
	} {
		c := silent((*cluster).lose) // somebody removed the pod by force
		back(c)
		c.steps(2)
		if n := c.run().Status.Keeper; n.Number != 2 || !apimeta.IsStatusConditionTrue(c.run().Status.Conditions, v1alpha1.KeeperAnswers) {
			t.Errorf("%s: %+v", name, n)
		}
	}
	// The cluster gave up on the pod, and no kubelet saw it end.
	given := silent(func(c *cluster) {
		pod := there[corev1.Pod](c, runNS, "keeper")
		pod.Status = corev1.PodStatus{Phase: corev1.PodFailed, Reason: "NodeLost"}
		if err := c.raw.Status().Update(ctx, pod); err != nil {
			t.Fatal(err)
		}
	})
	if there[corev1.Pod](given, runNS, "keeper") == nil {
		t.Error("the pod was removed before anybody knew that it ended")
	}
	c := silent((*cluster).lose)
	c.now = c.now.Add(podLimit)
	c.step()
	c.wantState(v1alpha1.StateRunning)
	c.now = c.now.Add(time.Second)
	c.step()
	if run := c.wantState(v1alpha1.StateInterrupted); run.Status.End.Reason != v1alpha1.EndKeeperLost || c.keepersMade() != 1 {
		t.Errorf("%+v", run.Status.End)
	}
}

// A run that was taken back ends and stays, so that a repeat of its request finds it.
func TestARunThatIsTakenBack(t *testing.T) {
	stop := func(c *cluster) {
		run := c.run()
		run.Spec.Stop = true
		if err := c.raw.Update(ctx, run); err != nil {
			t.Fatal(err)
		}
	}
	for steps, keepers := range map[int]int{0: 0, 4: 1} {
		c := usual(t)
		c.steps(steps)
		stop(c)
		c.steps(5)
		if run := c.wantState(v1alpha1.StateInterrupted); run.Status.End.Reason != v1alpha1.EndStopped || run.Status.ID == "" || c.keepersMade() != keepers {
			t.Errorf("after %d steps: %d keepers, %+v", steps, c.keepersMade(), run.Status)
		}
		c.now = c.now.Add(keptAfterEnd - time.Minute)
		c.step()
		c.wantState(v1alpha1.StateInterrupted)
	}
	// Its keeper stops a run that has begun. When that keeper is lost, no other one comes.
	c := usual(t)
	c.running()
	stop(c)
	c.steps(2)
	c.wantState(v1alpha1.StateRunning)
	c.lose()
	c.steps(2)
	if run := c.wantState(v1alpha1.StateInterrupted); run.Status.End.Reason != v1alpha1.EndStopped || c.keepersMade() != 1 {
		t.Errorf("%d keepers, %+v", c.keepersMade(), run.Status.End)
	}
}

// TestTheWayToRunning: the state follows the probes, forward only.
func TestTheWayToRunning(t *testing.T) {
	c := usual(t)
	c.steps(4)
	for i, w := range []struct {
		keeper, agent corev1.ContainerStatus
		want          v1alpha1.RunState
	}{
		{answers(false, false), answers(false, false), v1alpha1.StatePreparing},
		{answers(false, true), answers(true, true), v1alpha1.StatePreparing},
		{answers(true, true), answers(false, true), v1alpha1.StatePreparing}, // the machine has not spoken to its keeper
		{answers(true, false), answers(true, true), v1alpha1.StateWaiting},
		{answers(true, true), answers(true, false), v1alpha1.StateStarting},
		{answers(true, false), answers(true, false), v1alpha1.StateStarting},
		{answers(true, true), answers(true, true), v1alpha1.StateRunning},
		{answers(true, true), answers(true, false), v1alpha1.StateRunning},
		{answers(false, false), answers(false, false), v1alpha1.StateRunning},
	} {
		c.kubelet("keeper", "keeper", corev1.PodRunning, w.keeper)
		c.kubelet("agent", "agent", corev1.PodRunning, w.agent)
		c.step()
		if run := c.run(); run.Status.State != w.want || (run.Status.StartedAt != nil) != (w.want == v1alpha1.StateRunning) {
			t.Errorf("%d: %s, wanted %s", i, run.Status.State, w.want)
		}
	}
}

// What a keeper of this version cannot give is refused before anything is made, with the reason.
func TestRootAndServicesOfTheClusterAreRefused(t *testing.T) {
	raw := func(s string) apiextensionsv1.JSON { return apiextensionsv1.JSON{Raw: []byte(s)} }
	allow := func(s string) func(*v1alpha1.Run) {
		return func(r *v1alpha1.Run) { r.Spec.Settings = map[string]apiextensionsv1.JSON{"run.network.allow": raw(s)} }
	}
	clone := func(address string) func(*v1alpha1.Run) {
		return func(r *v1alpha1.Run) {
			r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: address}}
		}
	}
	for name, w := range map[string]struct {
		change func(*v1alpha1.Run)
		says   string
	}{
		"root by the setting": {func(r *v1alpha1.Run) {
			r.Spec.Settings = map[string]apiextensionsv1.JSON{"run.guest.user": raw(`"root"`)}
		}, "asks for root"},
		"root by sudo": {func(r *v1alpha1.Run) { r.Spec.Program.Argv = []v1alpha1.Argument{"/usr/bin/sudo", "id"} }, "asks for root"},
		"the usual user": {func(r *v1alpha1.Run) {
			r.Spec.Settings = map[string]apiextensionsv1.JSON{"run.guest.user": raw(`"agent"`)}
		}, ""},
		"a service by name":           {allow(`["api.openai.com","Git.example.com."]`), ""},
		"a service by pattern":        {allow(`["*.example.com"]`), ""},
		"a service by a star":         {allow(`["g*t.example.com:3000"]`), ""},
		"its repository":              {clone("https://git.example.com:3000/a/b.git"), ""},
		"the same name, another port": {clone("https://git.example.com:8443/a/b.git"), ""},
		"another host":                {allow(`["api.example.com"]`), ""},
		"no network": {func(r *v1alpha1.Run) {
			r.Spec.Settings = map[string]apiextensionsv1.JSON{"run.network.allow": raw(`["git.example.com"]`), "run.network.mode": raw(`"blocked"`)}
		}, ""},
	} {
		c := usual(t)
		p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
		p.Spec.GuardExceptions = []v1alpha1.GuardException{{Host: "git.example.com", Port: 3000, Reason: "our forge"}}
		if err := c.raw.Update(ctx, p); err != nil {
			t.Fatal(err)
		}
		run := c.run()
		w.change(run)
		if err := c.raw.Update(ctx, run); err != nil {
			t.Fatal(err)
		}
		c.steps(4)
		run = c.run()
		if w.says == "" {
			if run.Status.State != v1alpha1.StatePreparing || there[corev1.Pod](c, runNS, "keeper") == nil {
				t.Errorf("%s: %+v", name, run.Status)
				continue
			}
			// The keeper hears of an exception only when the run needs it, and then also what stays closed.
			told, _ := c.told()
			want := strings.HasPrefix(name, "a service") || name == "its repository"
			if got := len(told.Exceptions) == 1 && len(told.Closed) > 0; got != want {
				t.Errorf("%s: exceptions %+v, closed %v", name, told.Exceptions, told.Closed)
			}
			continue
		}
		if f := run.Status.Failure; run.Status.State != v1alpha1.StateFailed || f == nil || f.Code != "not_offered" || !strings.Contains(f.Message, w.says) || there[corev1.Pod](c, runNS, "keeper") != nil {
			t.Errorf("%s: %+v", name, run.Status)
		}
	}
}

func TestTheMachineIsLost(t *testing.T) {
	c := usual(t)
	c.running()
	if err := c.raw.Delete(ctx, there[corev1.Pod](c, runNS, "agent")); err != nil {
		t.Fatal(err)
	}
	// The keeper gets a while from the loss on, however long the run has lived.
	c.now = c.now.Add(3 * time.Hour)
	c.step()
	c.now = c.now.Add(machineGrace - time.Second)
	c.step()
	c.wantState(v1alpha1.StateRunning)
	c.now = c.now.Add(time.Second)
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); run.Status.End.Reason != v1alpha1.EndMachineLost || run.Status.Failure.Code != "machine_lost" {
		t.Errorf("%+v", run.Status)
	}
	if there[corev1.Pod](c, runNS, "agent") != nil {
		t.Error("a second machine")
	}
}

func TestNobodyWaitsForEver(t *testing.T) {
	c := usual(t)
	c.steps(4)
	c.now = c.now.Add(preparingLimit)
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); run.Status.End.Reason != v1alpha1.EndNotStarted {
		t.Errorf("%+v", run.Status)
	}

	// From there on the keeper holds the limits. Nobody else knows how far the run is.
	c = usual(t)
	c.running()
	c.now = c.now.Add(30 * time.Hour)
	c.step()
	c.wantState(v1alpha1.StateRunning)
	c.kubelet("keeper", "keeper", corev1.PodFailed, ended(3, `{"state":"failed","end":{"reason":"not_supplied"},"failure":"not_supplied","log":"whole"}`, c.now))
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); run.Status.End.Reason != v1alpha1.EndNotSupplied || run.Status.Failure.Code != "not_supplied" {
		t.Errorf("%+v", run.Status)
	}
	// The keeper has its time to write the end. Then all goes, although the object stays.
	c.steps(3)
	if there[corev1.Namespace](c, "", runNS) != nil {
		t.Error("the namespace is still there")
	}
	c.wantState(v1alpha1.StateFailed)
}

func TestDeletingTheRun(t *testing.T) {
	c := usual(t)
	c.running()
	pod := there[corev1.Pod](c, runNS, "keeper")
	pod.Finalizers = []string{"test/collecting"}
	if err := c.raw.Update(ctx, pod); err != nil {
		t.Fatal(err)
	}
	if err := c.raw.Delete(ctx, c.run()); err != nil {
		t.Fatal(err)
	}
	c.steps(3)
	c.wantState(v1alpha1.StateEnding)
	if there[corev1.Namespace](c, "", runNS) == nil || there[corev1.Pod](c, runNS, "agent") == nil {
		t.Fatal("the machine went while the keeper still collected")
	}
	pod = there[corev1.Pod](c, runNS, "keeper")
	pod.Finalizers = nil
	if err := c.raw.Update(ctx, pod); err != nil {
		t.Fatal(err)
	}
	c.steps(3)
	if there[corev1.Namespace](c, "", runNS) != nil || there[v1alpha1.Run](c, "team", "r") != nil || there[corev1.ConfigMap](c, system, "run-"+uid) != nil {
		t.Error("something is left")
	}
}

func TestTheCeiling(t *testing.T) {
	c := usual(t)
	for _, n := range []string{"1", "2"} {
		ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: namespacePrefix + strings.Repeat(n, 32), Labels: map[string]string{ManagedLabel: ManagedRun}}}
		if err := c.raw.Create(ctx, ns); err != nil {
			t.Fatal(err)
		}
	}
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); !strings.Contains(run.Status.Failure.Message, "at most 2 runs") {
		t.Errorf("%+v", run.Status.Failure)
	}
	if there[corev1.Namespace](c, "", runNS) != nil {
		t.Error("a third run started")
	}
}

func TestWhatThePlaceLacksIsRefused(t *testing.T) {
	work := func(change func(*corev1.Secret)) *corev1.Secret {
		s := &corev1.Secret{
			ObjectMeta: metav1.ObjectMeta{
				Namespace: "team", Name: "work", Labels: map[string]string{v1alpha1.AllowLabel: "use"},
				Annotations: map[string]string{v1alpha1.HostsAnnotation: "git.example.com, api.example.com"},
			},
			Data: map[string][]byte{"token": []byte("the-value")},
		}
		change(s)
		return s
	}
	names := func(secret, host string) func(*v1alpha1.Run) {
		return func(r *v1alpha1.Run) {
			r.Spec.Secrets = []v1alpha1.SecretRequest{{
				Name:   "git",
				Use:    v1alpha1.SecretUse{Hosts: []v1alpha1.Host{v1alpha1.Host(host)}, Header: "authorization", Variable: "KEY"},
				Source: &v1alpha1.SecretSource{KubernetesSecret: v1alpha1.SecretKey{Name: secret, Key: "token"}},
			}}
		}
	}
	none := func(*corev1.Secret) {}
	clone := func(address string) func(*v1alpha1.Run) {
		return func(r *v1alpha1.Run) {
			r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: address, KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "token"}}}
		}
	}
	login := func(v string) func(*corev1.Secret) {
		return func(s *corev1.Secret) { s.Data["token"] = []byte(v) }
	}
	for name, tc := range map[string]struct {
		run    func(*v1alpha1.Run)
		secret *corev1.Secret
		change func(*cluster)
		says   string
	}{
		"no policy": {change: func(c *cluster) { _ = c.raw.Delete(ctx, usualPolicy()) }, says: "no ClusterPolicy"},
		"level":     {run: func(r *v1alpha1.Run) { r.Spec.Level = v1alpha1.LevelSandbox }, says: `level "sandbox"`},
		"no kata": {change: func(c *cluster) {
			p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
			p.Spec.Levels[0].RuntimeClass = "gone"
			_ = c.raw.Update(ctx, p)
		}, says: `RuntimeClass "gone"`},
		"image": {run: func(r *v1alpha1.Run) { r.Spec.Image = "other" }, says: `no image named "other"`},
		"agent": {run: func(r *v1alpha1.Run) { r.Spec.Program = v1alpha1.Program{Kind: "agent", Agent: "coder"} }, says: `no image for "coder"`},
		"secret as environment": {run: func(r *v1alpha1.Run) {
			r.Spec.Inputs = &v1alpha1.Inputs{Environment: &v1alpha1.TextInput{KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "token"}}}
		}, secret: work(none), says: "cannot be the environment"},
		"secret as prompt": {run: func(r *v1alpha1.Run) {
			r.Spec.Inputs = &v1alpha1.Inputs{Prompt: &v1alpha1.TextInput{KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "token"}}}
		}, secret: work(func(s *corev1.Secret) { s.Annotations[v1alpha1.HostsAnnotation] = "" }), says: "cannot be the prompt"},
		"older than the rule": {change: func(c *cluster) {
			c.r.Holds = func(context.Context) (time.Time, error) { return c.now.Add(time.Second), nil }
		}, says: "older than the rule aviary-runs"},
		"no consent":               {run: names("work", "git.example.com"), secret: work(func(s *corev1.Secret) { s.Labels = nil }), says: "does not allow the use"},
		"other host":               {run: names("work", "evil.example.com"), secret: work(none), says: `does not allow the host "evil.example.com"`},
		"no hosts":                 {run: names("work", "git.example.com"), secret: work(func(s *corev1.Secret) { s.Annotations = nil }), says: "names no hosts"},
		"clone, other host":        {run: clone("https://evil.example.com/a"), secret: work(login("me:x")), says: `does not allow the host "evil.example.com"`},
		"clone, other port":        {run: clone("https://git.example.com:8443/a"), secret: work(login("me:x")), says: `does not allow the host "git.example.com:8443"`},
		"clone, no hosts":          {run: clone("https://git.example.com/a"), secret: work(func(s *corev1.Secret) { login("me:x")(s); s.Annotations = nil }), says: "does not allow the host"},
		"clone, no consent":        {run: clone("https://git.example.com/a"), secret: work(func(s *corev1.Secret) { login("me:x")(s); s.Labels = nil }), says: "does not allow the use"},
		"clone, a token alone":     {run: clone("https://git.example.com/a"), secret: work(login("x")), says: "not of the form name:token"},
		"clone, a header behind":   {run: clone("https://git.example.com/a"), secret: work(login("me:x\r\nhost: a")), says: "not of the form name:token"},
		"clone, a line at the end": {run: clone("https://git.example.com/a"), secret: work(login("me:x\n")), says: "not of the form name:token"},
		"no such secret":           {run: names("work", "git.example.com"), says: `no Secret "work"`},
		"no right":                 {run: names("private", "git.example.com"), says: "no right to read"},
		"key, no label":            {run: names("work", "api.example.com"), secret: work(func(s *corev1.Secret) { s.Labels = nil }), says: "does not allow the use"},
		"key, no hosts":            {run: names("work", "api.example.com"), secret: work(func(s *corev1.Secret) { s.Annotations = nil }), says: "names no hosts"},
		"key, another host":        {run: names("work", "evil.example.com"), secret: work(none), says: `does not allow the host "evil.example.com"`},
		"key, no such key":         {run: names("work", "api.example.com"), secret: work(func(s *corev1.Secret) { delete(s.Data, "token") }), says: `has no value "token"`},
		"key, a slot, and no host": {run: func(r *v1alpha1.Run) {
			names("work", "api.example.com")(r)
			r.Spec.Secrets[0].Use = v1alpha1.SecretUse{Slot: "a", Choice: "b"}
		}, secret: work(none), says: "A secret has one host."},
		"key, two hosts": {run: func(r *v1alpha1.Run) {
			names("work", "api.example.com")(r)
			r.Spec.Secrets[0].Use.Hosts = append(r.Spec.Secrets[0].Use.Hosts, "git.example.com")
		}, secret: work(none), says: "A secret has one host."},
		"key, a shared kernel": {run: func(r *v1alpha1.Run) {
			names("work", "api.example.com")(r)
			r.Spec.Level = v1alpha1.LevelContainer
		}, secret: work(none), change: func(c *cluster) {
			c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.SharedNode = true })
		}, says: "needs the level vm"},
	} {
		t.Run(name, func(t *testing.T) {
			if tc.run == nil {
				tc.run = func(*v1alpha1.Run) {}
			}
			c := usual(t, tc.run)
			if tc.secret != nil {
				if err := c.raw.Create(ctx, tc.secret); err != nil {
					t.Fatal(err)
				}
			}
			if tc.change != nil {
				tc.change(c)
			}
			c.step()
			run := c.wantState(v1alpha1.StateFailed)
			if !strings.Contains(run.Status.Failure.Message, tc.says) || run.Status.End.Reason != v1alpha1.EndNotStarted {
				t.Errorf("%+v", run.Status)
			}
			if there[corev1.Pod](c, runNS, "keeper") != nil {
				t.Error("a pod was made")
			}
			var copies corev1.SecretList
			if err := c.raw.List(ctx, &copies, client.InNamespace(runNS)); err != nil || len(copies.Items) > 0 {
				t.Errorf("a copy was made: %v %s", err, asJSON(copies.Items))
			}
		})
	}
}

func theSecrets(r *v1alpha1.Run) {
	key := v1alpha1.SecretKey{Name: "work", Key: "token"}
	r.Spec.Secrets = []v1alpha1.SecretRequest{{
		Name: "git", Use: v1alpha1.SecretUse{Slot: "a", Choice: "b"}, Source: &v1alpha1.SecretSource{KubernetesSecret: key},
	}}
	r.Spec.Inputs = &v1alpha1.Inputs{Environment: &v1alpha1.TextInput{KubernetesSecret: &v1alpha1.SecretKey{Name: "words", Key: "env"}},
		Files: &v1alpha1.Files{Kind: "git", URL: "https://GIT.example.com/team/a.git", KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "login"}}}
}

// The login of a private clone goes to the injector and nowhere else.
func TestTheLoginOfAClone(t *testing.T) {
	c := usual(t, func(r *v1alpha1.Run) {
		r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: "https://git.example.com/team/a.git", KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "login"}}}
	})
	if err := c.raw.Create(ctx, &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "work", Labels: map[string]string{v1alpha1.AllowLabel: "use"},
			Annotations: map[string]string{v1alpha1.HostsAnnotation: "git.example.com"}},
		Data: map[string][]byte{"token": []byte("the-value"), "login": []byte("me:the-login")},
	}); err != nil {
		t.Fatal(err)
	}
	c.running()
	pod := there[corev1.Pod](c, runNS, "keeper")
	name := ""
	for _, v := range pod.Spec.Volumes {
		if v.Name == "given" {
			name = v.Secret.SecretName
		}
	}
	if s := there[corev1.Secret](c, runNS, name); s == nil || len(s.Data) != 1 || string(s.Data["files.git"]) != "me:the-login" || !*s.Immutable {
		t.Fatalf("the injector has %+v", s)
	}
	for _, one := range pod.Spec.Containers {
		at, has := mounts(one)["given"]
		if has != (one.Name == "injector") || has && (at != "/etc/aviary-given" || !slices.Equal(one.Args[len(one.Args)-2:], []string{"--given", at})) {
			t.Errorf("%s has the login: %v at %q, %v", one.Name, has, at, one.Args)
		}
	}
	var all corev1.SecretList
	if err := c.raw.List(ctx, &all, client.InNamespace(runNS)); err != nil {
		t.Fatal(err)
	}
	for _, s := range all.Items {
		for file, value := range s.Data {
			if s.Name != name && strings.Contains(string(value), "the-login") {
				t.Errorf("%s of %s has the login", file, s.Name)
			}
		}
	}
	var maps corev1.ConfigMapList
	var pods corev1.PodList
	if err := errors.Join(c.raw.List(ctx, &maps), c.raw.List(ctx, &pods)); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(asJSON(maps)+asJSON(pods)+asJSON(c.run()), "the-login") {
		t.Error("the login is in clear")
	}
	// Only the first keeper clones.
	c.lose()
	c.steps(2)
	if next := there[corev1.Pod](c, runNS, "keeper"); next == nil || strings.Contains(asJSON(next.Spec), "given") {
		t.Errorf("the second keeper: %+v", next)
	}
}

const theKey = "stand-in-key-0123456789"

func oneKey(r *v1alpha1.Run) {
	r.Spec.Secrets = []v1alpha1.SecretRequest{{
		Name: "model", Use: v1alpha1.SecretUse{Hosts: []v1alpha1.Host{"api.example.com"}, Header: "x-api-key", Variable: "KEY"},
		Source: &v1alpha1.SecretSource{KubernetesSecret: v1alpha1.SecretKey{Name: "work", Key: "token"}},
	}}
}

func theSource() *corev1.Secret {
	return &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "work", Labels: map[string]string{v1alpha1.AllowLabel: "use"},
			Annotations: map[string]string{v1alpha1.HostsAnnotation: "git.example.com,api.example.com"}},
		Data: map[string][]byte{"token": []byte(theKey), "login": []byte("me:the-login"), "other": []byte("the-other")},
	}
}

// givenOf is the Secret that the keeper pod mounts for its injector.
func (c *cluster) givenOf() *corev1.Secret {
	c.t.Helper()
	for _, v := range there[corev1.Pod](c, runNS, "keeper").Spec.Volumes {
		if v.Name == "given" {
			return there[corev1.Secret](c, runNS, v.Secret.SecretName)
		}
	}
	c.t.Fatal("the keeper has nothing given")
	return nil
}

// The keys of a run are copied into its namespace for the injector, and are nowhere else. A later change of the
// team's Secret does not reach the run.
func TestTheKeyOfARunIsCopiedForTheInjector(t *testing.T) {
	c := usual(t, oneKey, func(r *v1alpha1.Run) {
		r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: "https://git.example.com/team/a.git", KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "login"}}}
	})
	if err := c.raw.Create(ctx, theSource()); err != nil {
		t.Fatal(err)
	}
	c.running()
	given := c.givenOf()
	name := given.Name
	if name != "given" || !*given.Immutable || len(given.Data) != 2 ||
		string(given.Data["model"]) != theKey || string(given.Data["files.git"]) != "me:the-login" {
		t.Fatalf("the injector has %s %q", name, given.Data)
	}
	for _, one := range there[corev1.Pod](c, runNS, "keeper").Spec.Containers {
		if _, has := mounts(one)["given"]; has != (one.Name == "injector") {
			t.Errorf("%s has the keys: %v", one.Name, has)
		}
	}
	nowhere := func() {
		t.Helper()
		var secrets corev1.SecretList
		var maps corev1.ConfigMapList
		var pods corev1.PodList
		if err := errors.Join(c.raw.List(ctx, &secrets, client.InNamespace(runNS)), c.raw.List(ctx, &maps), c.raw.List(ctx, &pods)); err != nil {
			t.Fatal(err)
		}
		all := asJSON(maps) + asJSON(pods) + asJSON(c.run())
		for _, s := range secrets.Items {
			if s.Name != name {
				for _, v := range s.Data {
					all += string(v)
				}
			}
		}
		for _, value := range []string{theKey, "the-login", "the-other", base64.StdEncoding.EncodeToString([]byte(theKey))} {
			if strings.Contains(all, value) {
				t.Errorf("%q is outside the copy", value)
			}
		}
	}
	nowhere()
	// The source changes, loses its consent and goes: the copy stays as it was.
	source := there[corev1.Secret](c, "team", "work")
	source.Data["token"], source.Labels = []byte("another-value-of-later"), nil
	if err := c.raw.Update(ctx, source); err != nil {
		t.Fatal(err)
	}
	c.steps(2)
	if err := c.raw.Delete(ctx, source); err != nil {
		t.Fatal(err)
	}
	c.steps(2)
	if now := there[corev1.Secret](c, runNS, name); now == nil || string(now.Data["model"]) != theKey {
		t.Errorf("the copy: %+v", now)
	}
	// A later keeper only collects.
	c.lose()
	c.steps(2)
	if next := there[corev1.Pod](c, runNS, "keeper"); next == nil || strings.Contains(asJSON(next.Spec), "given") {
		t.Errorf("the second keeper: %+v", next)
	}
	nowhere()
}

// Without the word of the administrator no Secret is even read: also with a policy from before the word.
func TestWithoutTheWordNoSecretIsRead(t *testing.T) {
	prompt := func(r *v1alpha1.Run) {
		r.Spec.Inputs = &v1alpha1.Inputs{Environment: &v1alpha1.TextInput{KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "token"}}}
	}
	clone := func(r *v1alpha1.Run) {
		r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: "https://git.example.com/a", KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "login"}}}
	}
	const none = "This cluster does not allow keys for runs. Its administrator decides that with the word secrets of the ClusterPolicy."
	want := map[v1alpha1.SecretsMode]string{"": none, v1alpha1.SecretsRefuse: none,
		v1alpha1.SecretsSealed: "This cluster takes no key from a Kubernetes Secret. Send the value sealed: name no source for the secret."}
	for word := range want {
		for name, change := range map[string]func(*v1alpha1.Run){"a key": oneKey, "a clone": clone, "an environment": prompt} {
			c := usual(t, change)
			c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.Secrets = word })
			if err := c.raw.Create(ctx, theSource()); err != nil {
				t.Fatal(err)
			}
			c.step()
			run := c.wantState(v1alpha1.StateFailed)
			if run.Status.Failure.Message != want[word] {
				t.Errorf("%q, %s: %+v", word, name, run.Status.Failure)
			}
			if slices.ContainsFunc(c.calls, func(call string) bool { return strings.HasPrefix(call, "get secrets team/") }) {
				t.Errorf("%q, %s: the Secret was read", word, name)
			}
			if there[corev1.Pod](c, runNS, "keeper") != nil {
				t.Errorf("%q, %s: a pod was made", word, name)
			}
		}
	}
}

// A prompt and an environment are not taken from a Secret, and no value of one is copied.
func TestNoEnvironmentFromASecretIsCopied(t *testing.T) {
	c := usual(t, theSecrets)
	words := &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "words", Labels: map[string]string{v1alpha1.AllowLabel: "use"}},
		Data: map[string][]byte{"env": []byte("the-environment")}}
	for _, s := range []*corev1.Secret{theSource(), words} {
		if err := c.raw.Create(ctx, s); err != nil {
			t.Fatal(err)
		}
	}
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); run.Status.Failure.Code != "not_offered" {
		t.Errorf("%+v", run.Status.Failure)
	}
	var pods corev1.PodList
	var maps corev1.ConfigMapList
	var copies corev1.SecretList
	if err := errors.Join(c.raw.List(ctx, &pods, client.InNamespace(runNS)), c.raw.List(ctx, &maps), c.raw.List(ctx, &copies, client.InNamespace(runNS))); err != nil {
		t.Fatal(err)
	}
	if len(pods.Items)+len(copies.Items) > 0 {
		t.Errorf("made: %s %s", asJSON(pods), asJSON(copies))
	}
	all := asJSON(maps) + asJSON(c.run().Status)
	for _, value := range []string{theKey, "the-environment", "the-login"} {
		if strings.Contains(all, value) {
			t.Errorf("%q is in clear", value)
		}
	}
}

// What the API server says about a Secret that it does not take can quote it. That text is not passed on.
func TestAnErrorAboutTheCopyHasNoValue(t *testing.T) {
	c := usual(t, oneKey)
	if err := c.raw.Create(ctx, theSource()); err != nil {
		t.Fatal(err)
	}
	c.fail = func(call string) error {
		if strings.HasPrefix(call, "create secrets "+runNS+"/given") {
			return errors.New("a webhook quotes " + theKey)
		}
		return nil
	}
	var said []string
	for range 6 {
		if _, err := c.r.Reconcile(ctx, ctrl.Request{NamespacedName: refName}); err != nil {
			said = append(said, err.Error())
		}
	}
	if len(said) == 0 {
		t.Fatal("the copy was not refused")
	}
	if all := strings.Join(said, "\n") + asJSON(c.run()); strings.Contains(all, theKey) {
		t.Errorf("the value is in an error: %s", all)
	}
}

// The document of the administrator and the word on a shared node go to the keeper, which carries them out.
func TestThePolicyOfTheClusterGoesToTheKeeper(t *testing.T) {
	c := usual(t)
	p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
	p.Spec.Policy = &v1alpha1.PolicyDocument{Document: "version: 1", SHA384: someDigest}
	p.Spec.SharedNode = true
	if err := c.raw.Update(ctx, p); err != nil {
		t.Fatal(err)
	}
	c.steps(4)
	c.wantState(v1alpha1.StatePreparing)
	told, _ := c.told()
	if d := told.ClusterPolicy; d == nil || d.Document != "version: 1" || d.SHA384 != string(someDigest) || !told.SharedNode {
		t.Errorf("the keeper is told %+v, shared node %v", told.ClusterPolicy, told.SharedNode)
	}
}

func TestNoRunWhileTheRulesDoNotHold(t *testing.T) {
	c := usual(t)
	c.r.Holds = func(context.Context) (time.Time, error) { return time.Time{}, &NotHeld{"gone"} }
	c.steps(3)
	c.wantState("")
	c.r.Holds = func(context.Context) (time.Time, error) { return time.Time{}, nil } // since when, nobody knows
	c.steps(3)
	c.wantState("")
	if there[corev1.Namespace](c, "", runNS) != nil {
		t.Error("the run started")
	}
	c.r.Holds = func(context.Context) (time.Time, error) { return c.now, nil }
	c.step()
	c.wantState(v1alpha1.StatePreparing)
}

func TestGuard(t *testing.T) {
	made := time.Date(2026, 12, 24, 10, 0, 0, 0, time.UTC)
	stamp := func(at time.Time) metav1.ObjectMeta {
		return metav1.ObjectMeta{Name: "aviary-runs", CreationTimestamp: metav1.Time{Time: at}}
	}
	rules := []client.Object{
		&admissionv1.ValidatingAdmissionPolicy{ObjectMeta: stamp(made)},
		&admissionv1.ValidatingAdmissionPolicyBinding{ObjectMeta: stamp(made.Add(time.Hour))},
	}
	by := func(name string) error {
		return apierrors.NewForbidden(schema.GroupResource{}, "x", errors.New("ValidatingAdmissionPolicy '"+name+"' with binding 'x' denied request"))
	}
	deny := func(kind string) error {
		return by(map[string]string{"Run": "aviary-runs", "ConfigMap": "aviary-operator", "Namespace": "aviary-namespaces"}[kind])
	}
	tries := 0
	guard := func(answer func(kind string) error, rules ...client.Object) *Guard {
		c := newCluster(t, rules...)
		return &Guard{System: system, Now: c.r.Now, Live: c.raw, Client: interceptor.NewClient(c.raw, interceptor.Funcs{
			Create: func(_ context.Context, _ client.WithWatch, o client.Object, opts ...client.CreateOption) error {
				if options := (&client.CreateOptions{}).ApplyOptions(opts); !slices.Equal(options.DryRun, []string{metav1.DryRunAll}) {
					t.Fatal("the test writes something")
				}
				tries++
				return answer(asKind(o))
			},
		})}
	}
	g := guard(deny, rules...)
	// The younger one counts, and the time in which an API server may not know it yet.
	if from, err := g.Check(ctx); err != nil || !from.Equal(made.Add(time.Hour+settle)) {
		t.Errorf("%v %v", from, err)
	}
	if _, err := g.Check(ctx); err != nil || tries != 3 {
		t.Errorf("asked %d times: %v", tries, err)
	}
	// Somebody removes the binding and brings it back, within the minute for which the answer is kept.
	if err := g.Live.(client.Client).Delete(ctx, rules[1]); err != nil {
		t.Fatal(err)
	}
	var open *NotHeld
	if _, err := g.Check(ctx); !errors.As(err, &open) {
		t.Errorf("no binding: %v", err)
	}
	back := &admissionv1.ValidatingAdmissionPolicyBinding{ObjectMeta: stamp(made.Add(2 * time.Hour))}
	if err := g.Live.(client.Client).Create(ctx, back); err != nil {
		t.Fatal(err)
	}
	if from, err := g.Check(ctx); err != nil || !from.Equal(made.Add(2*time.Hour+settle)) || tries != 6 {
		t.Errorf("%v %v after %d", from, err, tries)
	}

	for _, kind := range []string{"Run", "ConfigMap", "Namespace"} {
		for name, answer := range map[string]struct {
			err  error
			says string
		}{
			"let through":     {nil, "does not hold"},
			"quota":           {apierrors.NewForbidden(schema.GroupResource{}, "x", errors.New("exceeded quota")), "exceeded quota"},
			"a foreign rule":  {by("company-labels"), "the policy company-labels of this cluster refused"},
			"server in need":  {apierrors.NewInternalError(errors.New("etcd")), ""},
			"no server there": {errors.New("connection refused"), ""},
		} {
			_, err := guard(func(k string) error {
				if k == kind {
					return answer.err
				}
				return deny(k)
			}, rules...).Check(ctx)
			if err == nil || !strings.Contains(err.Error(), answer.says) || errors.As(err, new(*NotHeld)) != (answer.says != "") {
				t.Errorf("%s, %s: %v", kind, name, err)
			}
		}
	}
}

func asKind(o client.Object) string {
	switch o.(type) {
	case *v1alpha1.Run:
		return "Run"
	case *corev1.ConfigMap:
		return "ConfigMap"
	}
	return "Namespace"
}

// TestTheStatusFailsAfterTheNamespace: without the name in the status no client finds the keeper.
func TestTheStatusFailsAfterTheNamespace(t *testing.T) {
	c := usual(t)
	made, failed := false, false
	c.fail = func(call string) error {
		if strings.HasPrefix(call, "create namespaces ") {
			made = true
		}
		if made && !failed && call == "patch runs/status team/r" {
			failed = true
			return apierrors.NewInternalError(errors.New("etcd"))
		}
		return nil
	}
	if _, err := c.r.Reconcile(ctx, ctrl.Request{NamespacedName: refName}); err == nil || !failed {
		t.Fatalf("nothing failed: %v", err)
	}
	c.running()
	if got := c.run().Status.Namespace; got != runNS {
		t.Errorf("the status names %q", got)
	}
}

// TestAHelperOutlivesTheKeeper: the pod still counts as running then.
func TestAHelperOutlivesTheKeeper(t *testing.T) {
	c := usual(t)
	c.running()
	c.kubelet("keeper", "keeper", corev1.PodRunning, ended(0, exited, c.now))
	c.step()
	c.wantState(v1alpha1.StateCompleted)

	c = usual(t)
	c.running()
	c.kubelet("keeper", "keeper", corev1.PodRunning, ended(137, "", c.now))
	c.step()
	if c.wantState(v1alpha1.StateRunning); there[corev1.Pod](c, runNS, "keeper") != nil {
		t.Error("the pod of a keeper that ended is still there")
	}
}

func TestADeadNode(t *testing.T) {
	for name, remove := range map[string]bool{"the run waits": false, "the run was deleted": true} {
		t.Run(name, func(t *testing.T) {
			c := usual(t)
			c.running()
			pod := there[corev1.Pod](c, runNS, "keeper")
			pod.Finalizers = []string{"test/dead-node"}
			ns := there[corev1.Namespace](c, "", runNS)
			ns.Finalizers = []string{"test/dead-node"}
			if err := errors.Join(c.raw.Update(ctx, pod), c.raw.Update(ctx, ns), c.raw.Delete(ctx, pod)); err != nil {
				t.Fatal(err)
			}
			if remove {
				if err := c.raw.Delete(ctx, c.run()); err != nil {
					t.Fatal(err)
				}
			}
			at := there[corev1.Pod](c, runNS, "keeper").DeletionTimestamp.Time
			c.now = at.Add(stuckLimit)
			c.steps(2)
			if s := c.run().Status.State; s.Ended() || there[corev1.Namespace](c, "", runNS).DeletionTimestamp != nil {
				t.Fatalf("given up too early: %s", s)
			}
			c.now = c.now.Add(time.Second)
			c.steps(3)
			if !remove { // nobody knows what the node still runs, so the run waits and says so
				c.wantState(v1alpha1.StateRunning)
				if c.keepersMade() != 1 || !apimeta.IsStatusConditionFalse(c.run().Status.Conditions, v1alpha1.KeeperAnswers) {
					t.Errorf("%d keepers, %+v", c.keepersMade(), c.run().Status)
				}
				return
			}
			gone := there[corev1.Namespace](c, "", runNS).DeletionTimestamp
			if gone == nil {
				t.Fatal("the namespace waits for the dead node")
			}
			c.now = gone.Add(stuckLimit + time.Second)
			c.step()
			if there[v1alpha1.Run](c, "team", "r") != nil {
				t.Error("the Run waits for the dead node")
			}
		})
	}
}

// blocked is a run whose machine does not go when it is deleted. The keeper has reported its end.
func blocked(t *testing.T, remove bool) *cluster {
	c := usual(t)
	c.running()
	agent := there[corev1.Pod](c, runNS, "agent")
	agent.Finalizers = []string{"test/still-there"}
	// Something that is not ours, put there by the administrator.
	other := &corev1.Pod{ObjectMeta: meta(runNS, "debug")}
	if err := errors.Join(c.raw.Update(ctx, agent), c.raw.Create(ctx, other)); err != nil {
		t.Fatal(err)
	}
	if remove {
		if err := c.raw.Delete(ctx, c.run()); err != nil {
			t.Fatal(err)
		}
	} else {
		c.kubelet("keeper", "keeper", corev1.PodSucceeded, ended(0, exited, c.now))
	}
	return c
}

func (c *cluster) free(name string) {
	c.t.Helper()
	p := there[corev1.Pod](c, runNS, name)
	p.Finalizers = nil
	if err := c.raw.Update(ctx, p); err != nil {
		c.t.Fatal(err)
	}
}

// TestPodsGoBeforeTheNamespace: a namespace on its way out may lose its NetworkPolicies first
// (CVE-2024-7598), so no pod may be left when it goes.
func TestPodsGoBeforeTheNamespace(t *testing.T) {
	for name, remove := range map[string]bool{"the run ends": false, "the run was deleted": true} {
		t.Run(name, func(t *testing.T) {
			c := blocked(t, remove)
			c.steps(6)
			if there[corev1.Pod](c, runNS, "agent").DeletionTimestamp == nil {
				t.Fatal("nobody removes the machine")
			}
			for _, p := range []string{"keeper", "debug"} {
				if there[corev1.Pod](c, runNS, p) != nil {
					t.Errorf("the pod %s is still there", p)
				}
			}
			if slices.Contains(c.calls, "delete namespaces /"+runNS) {
				t.Fatal("the namespace goes while the program still runs")
			}
			c.free("agent")
			c.steps(2)
			if there[corev1.Namespace](c, "", runNS) != nil {
				t.Error("the namespace stays")
			}
			if gone := there[v1alpha1.Run](c, "team", "r") == nil; gone != remove {
				t.Errorf("the Run is gone: %v", gone)
			}
		})
	}
}

func TestAMachineOnADeadNode(t *testing.T) {
	for version, first := range map[string]bool{
		"v1.33.0": true, "v1.35.2+k3s1": true, "v2.0.0": true, "v1.32.9": false, "v1.30.1-eks-1": false, "": false, "unknown": false,
	} {
		for _, remove := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s removed %v", version, remove), func(t *testing.T) {
				c := blocked(t, remove)
				c.r.Version = func(context.Context) (string, error) { return version, nil }
				c.steps(6)
				deleted := func() bool { return slices.Contains(c.calls, "delete namespaces /"+runNS) }
				c.now = there[corev1.Pod](c, runNS, "agent").DeletionTimestamp.Add(stuckLimit)
				c.step()
				if deleted() {
					t.Fatal("given up too early")
				}
				c.now = c.now.Add(time.Second)
				c.step()
				if deleted() != first {
					t.Fatalf("the namespace was deleted: %v", !first)
				}
				if first {
					return
				}
				// The namespace stays, and the client sees that its run is over.
				run := c.run()
				why := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.NamespaceRemoved)
				if !run.Status.State.Ended() || run.Status.EndedAt == nil || why == nil || why.Status != metav1.ConditionFalse ||
					!strings.Contains(why.Message, "agent") || !strings.Contains(why.Message, runNS) {
					t.Fatalf("%+v", run.Status)
				}
				if remove && run.Status.End.Reason != v1alpha1.EndMachineLost {
					t.Errorf("%+v", run.Status.End)
				}
				version := run.ResourceVersion
				if !remove {
					if c.step(); c.run().ResourceVersion != version {
						t.Error("the same words are written again and again")
					}
					c.free("agent")
					c.steps(2)
					if there[corev1.Namespace](c, "", runNS) != nil || !apimeta.IsStatusConditionTrue(c.run().Status.Conditions, v1alpha1.NamespaceRemoved) {
						t.Errorf("the namespace stays: %+v", c.run().Status.Conditions)
					}
					return
				}
				c.step()
				if there[v1alpha1.Run](c, "team", "r") != nil {
					t.Error("the Run waits for the dead node")
				}
				l := &Leftovers{c.r}
				look := func() {
					if _, err := l.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Name: runNS}}); err != nil {
						t.Fatal(err)
					}
				}
				if look(); deleted() {
					t.Fatal("the namespace goes while the program may still run")
				}
				c.free("agent")
				if look(); there[corev1.Namespace](c, "", runNS) != nil {
					t.Error("the namespace stays for ever")
				}
			})
		}
	}
}

// TestTheChoiceStays: the ClusterPolicy changes between the keeper and the machine.
func TestTheChoiceStays(t *testing.T) {
	c := usual(t)
	c.steps(2)
	if there[corev1.Pod](c, runNS, "keeper") == nil || there[corev1.Pod](c, runNS, "agent") != nil {
		t.Fatal("the test needs the moment between the two pods")
	}
	p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
	p.Spec.Images[0].Reference = strings.Replace(agentI, "sha256:c", "sha256:d", 1)
	p.Spec.Levels[0].RuntimeClass = "other"
	if err := c.raw.Update(ctx, p); err != nil {
		t.Fatal(err)
	}
	c.steps(2)
	agent := there[corev1.Pod](c, runNS, "agent")
	told, _ := c.told()
	if agent.Spec.Containers[0].Image != agentI || *agent.Spec.RuntimeClassName != "kata" || told.Run.Level != "vm" || !strings.HasSuffix(agentI, "@"+told.Run.Image.Digest) || c.run().Status.Image.Reference != agentI {
		t.Errorf("the machine is %s, the keeper is told %+v", agent.Spec.Containers[0].Image, told.Run)
	}
}

func TestExceptionsThatNobodyMayAskFor(t *testing.T) {
	var asked []v1alpha1.GuardException
	for _, h := range []string{
		"kubernetes.default", "kubernetes.default.svc", "Kubernetes.Default.svc.cluster.local.", "kubernetes.default.svc.other.domain", "kubernetes",
		"core.aviary-system", "CORE.aviary-system.svc.", "x.core.aviary-system.svc.cluster.local", "10.43.0.1", "192.0.2.10.", "a.0x7f", "", ".", "..",
		"Git.example.com.", "huginn.odin.svc", "my-kubernetes.default.svc",
	} {
		asked = append(asked, v1alpha1.GuardException{Host: v1alpha1.Host(h), Port: 443})
	}
	var got []string
	for _, e := range allowedExceptions(system, asked) {
		got = append(got, string(e.Host))
	}
	if !slices.Equal(got, []string{"git.example.com", "huginn.odin.svc", "my-kubernetes.default.svc"}) {
		t.Errorf("%q", got)
	}
	// Behind these ports is the kubelet of a node, also of one that came a moment ago and is on no list yet.
	if got := allowedExceptions(system, []v1alpha1.GuardException{{Host: "git.example.com", Port: 10250}, {Host: "git.example.com", Port: 10255}}); len(got) > 0 {
		t.Errorf("%v", got)
	}
}

func TestWhatAnExceptionOpens(t *testing.T) {
	ranges := func(list ...string) (out []netip.Prefix) {
		for _, s := range list {
			out = append(out, netip.MustParsePrefix(s))
		}
		return out
	}
	cfg := Config{Ranges: ranges("10.42.0.0/16", "192.0.2.0/24", "192.0.2.99/32", "198.51.100.0/28"), APIServer: ranges("192.0.2.8/29", "198.51.100.0/24")}
	var got []string
	for _, p := range opened(cfg, ranges("10.42.1.0/24", "192.0.2.7/32", "192.0.2.8/29", "192.0.2.99/32", "198.51.100.0/24")) {
		got = append(got, p.IPBlock.CIDR+" but "+strings.Join(p.IPBlock.Except, " "))
	}
	// The nodes and the API server stay closed, and a range that lies in one of the API server is not opened.
	if want := []string{"10.42.0.0/16 but ", "192.0.2.0/24 but 192.0.2.7/32 192.0.2.8/29 192.0.2.99/32"}; !slices.Equal(got, want) {
		t.Errorf("%q", got)
	}
}

func access(name, runUID string, minutes int32, at time.Time) *v1alpha1.RunAccess {
	return &v1alpha1.RunAccess{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: name, CreationTimestamp: metav1.Time{Time: at}},
		Spec: v1alpha1.RunAccessSpec{
			CreatedBy: "ann", Run: &v1alpha1.RunRef{Name: "r", UID: runUID}, PublicKey: "key-of-" + name, Role: "use", ValidMinutes: minutes,
		},
	}
}

func TestWhoMayEnter(t *testing.T) {
	c := usual(t)
	c.steps(4)
	keys := func() string {
		c.step()
		var told struct{ Access json.RawMessage }
		if err := json.Unmarshal([]byte(there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]), &told); err != nil {
			t.Fatal(err)
		}
		return string(told.Access)
	}
	other := "0b1c2d3e-0000-4000-8000-000000000002"
	for _, a := range []*v1alpha1.RunAccess{access("good", uid, 30, c.now), access("later-run", other, 30, c.now), access("short", uid, 1, c.now)} {
		if err := c.raw.Create(ctx, a); err != nil {
			t.Fatal(err)
		}
	}
	if got := keys(); !strings.Contains(got, `"created_at":"`+c.now.UTC().Format(time.RFC3339)+`"`) {
		t.Errorf("nobody is told when an access was created: %s", got)
	}
	if got := keys(); !strings.Contains(got, "key-of-good") || !strings.Contains(got, "key-of-short") || strings.Contains(got, "key-of-later-run") {
		t.Errorf("%s", got)
	}
	c.now = c.now.Add(time.Minute)
	if got := keys(); strings.Contains(got, "key-of-short") || !strings.Contains(got, "key-of-good") {
		t.Errorf("an expired key enters: %s", got)
	}
	a := &Accesses{c.r}
	for _, name := range []string{"good", "later-run", "short"} {
		if _, err := a.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Namespace: "team", Name: name}}); err != nil {
			t.Fatal(err)
		}
		if left := there[v1alpha1.RunAccess](c, "team", name) != nil; left != (name == "good") {
			t.Errorf("%s: there %v", name, left)
		}
	}
	// An access from before the rule on who made it, and a time in which the rule does not hold.
	holds := c.r.Holds
	c.r.Holds = func(context.Context) (time.Time, error) { return c.now.Add(-time.Second), nil }
	if got := keys(); got != "[]" {
		t.Errorf("an access that nobody checked enters: %s", got)
	}
	c.r.Holds = holds
	if got := keys(); !strings.Contains(got, "key-of-good") {
		t.Errorf("the access is lost: %s", got)
	}
	c.r.Holds = func(context.Context) (time.Time, error) { return time.Time{}, &NotHeld{"gone"} }
	if got := keys(); got != "[]" {
		t.Errorf("somebody enters while the rule is gone: %s", got)
	}
	c.r.Holds = func(context.Context) (time.Time, error) { return time.Time{}, nil }
	if got := keys(); got != "[]" {
		t.Errorf("somebody enters while nobody knows since when the rule is there: %s", got)
	}
	if _, err := a.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Namespace: "team", Name: "good"}}); err != nil {
		t.Fatal(err)
	}
	c.r.Holds = holds
	if got := keys(); !strings.Contains(got, "key-of-good") {
		t.Errorf("the access is lost: %s", got)
	}
	if err := c.raw.Create(ctx, access("unchecked", uid, 30, c.now.Add(-time.Minute))); err != nil {
		t.Fatal(err)
	}
	c.r.Holds = func(context.Context) (time.Time, error) { return c.now.Add(-time.Minute).Add(time.Second), nil }
	if _, err := a.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Namespace: "team", Name: "unchecked"}}); err != nil {
		t.Fatal(err)
	}
	if there[v1alpha1.RunAccess](c, "team", "unchecked") != nil {
		t.Error("an access that nobody checked stays")
	}
	c.r.Holds = holds
	if err := c.raw.Delete(ctx, there[v1alpha1.RunAccess](c, "team", "good")); err != nil {
		t.Fatal(err)
	}
	if got := keys(); got != "[]" {
		t.Errorf("a key that was taken away enters: %s", got)
	}
}

func TestLeftovers(t *testing.T) {
	c := usual(t)
	c.running()
	l := &Leftovers{c.r}
	look := func(name string) {
		t.Helper()
		if _, err := l.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Name: name}}); err != nil {
			t.Fatal(err)
		}
	}
	look(runNS)
	if there[corev1.Pod](c, runNS, "keeper") == nil {
		t.Fatal("a living run was removed")
	}
	// Namespaces of others with our label, and one that claims to be of a run it is not of.
	for name, annotations := range map[string]map[string]string{
		"prod":                                  {runUIDAnnotation: uid, runNameAnnotation: "gone", runNamespaceAnnotation: "team"},
		"aviary-run-" + strings.Repeat("3", 32): {runUIDAnnotation: uid, runNameAnnotation: "gone", runNamespaceAnnotation: "team"},
		"aviary-run-" + strings.Repeat("4", 32): nil,
	} {
		ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{ManagedLabel: ManagedRun}, Annotations: annotations}}
		if err := c.raw.Create(ctx, ns); err != nil {
			t.Fatal(err)
		}
		look(name)
		if there[corev1.Namespace](c, "", name) == nil {
			t.Errorf("the namespace %s of somebody else was removed", name)
		}
	}
	// Somebody takes the finalizer off and deletes the Run.
	run := c.run()
	run.Finalizers = nil
	if err := errors.Join(c.raw.Update(ctx, run), c.raw.Delete(ctx, run)); err != nil {
		t.Fatal(err)
	}
	for range 3 {
		look(runNS)
	}
	if there[corev1.Namespace](c, "", runNS) != nil || there[corev1.ConfigMap](c, system, "run-"+uid) != nil {
		t.Error("the namespace of a run that is gone is still there")
	}
}

func TestPlace(t *testing.T) {
	c := usual(t)
	p := &Place{c.r}
	look := func() v1alpha1.ClusterPolicyStatus {
		t.Helper()
		if _, err := p.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Name: "aviary"}}); err != nil {
			t.Fatal(err)
		}
		return there[v1alpha1.ClusterPolicy](c, "", "aviary").Status
	}
	publish := func(text string) {
		t.Helper()
		keys := there[corev1.ConfigMap](c, system, "core-keys")
		keys.Data["keys.json"] = text
		if err := c.raw.Update(ctx, keys); err != nil {
			t.Fatal(err)
		}
	}
	publish(`[{"alg":"ML-DSA-87","key_id":"` + someDigest + `"}]`)
	if s := look(); !slices.Equal(s.Levels, []v1alpha1.Level{"vm", "container"}) || s.MaxRuns != 2 || s.CoreKeys != nil || s.CoreFingerprint != "" {
		t.Errorf("a core signs with two keys or not at all: %+v", s)
	}
	good := coreKeysOf(someDigest, someDigest).Data["keys.json"]
	publish(good)
	s := look()
	if len(s.CoreKeys) != 2 || s.CoreKeys[0].KeyID != someDigest || s.CoreFingerprint != fingerprint(s.CoreKeys) || s.CoreFingerprint == "" {
		t.Errorf("%+v", s)
	}
	publish(`[{"alg":"none","key_id":"x"},{"alg":"ML-DSA-87","key_id":"x"}]`)
	if now := look(); len(now.CoreKeys) != 2 || now.CoreFingerprint != s.CoreFingerprint {
		t.Errorf("nonsense replaced a fingerprint: %+v", now)
	}
	if m := there[corev1.ConfigMap](c, system, "place"); m.Data["readers.json"] != `["auditor"]` || m.Data["trusted_since"] == "" {
		t.Errorf("%v", m.Data)
	}
	for name, holds := range map[string]error{"the rule is gone": &NotHeld{"gone"}, "nobody knows since when": nil} {
		c.r.Holds = func(context.Context) (time.Time, error) { return c.now, nil }
		look()
		c.r.Holds = func(context.Context) (time.Time, error) { return time.Time{}, holds }
		look()
		if m := there[corev1.ConfigMap](c, system, "place"); m.Data["trusted_since"] != "" {
			t.Errorf("%s: the core trusts accesses that nobody checks: %v", name, m.Data)
		}
	}
	if err := c.raw.Delete(ctx, usualPolicy()); err != nil {
		t.Fatal(err)
	}
	if _, err := p.Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Name: "aviary"}}); err != nil {
		t.Fatal(err)
	}
	if m := there[corev1.ConfigMap](c, system, "place"); m.Data["readers.json"] != `[]` {
		t.Errorf("readers stayed without a policy: %v", m.Data)
	}
}

func TestNetworkRules(t *testing.T) {
	c := usual(t)
	p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
	p.Spec.GuardExceptions = []v1alpha1.GuardException{{Host: "git.example.com", Port: 3000, Reason: "our forge"}, {Host: "kubernetes.default.svc", Port: 443}}
	exceptions := p.Spec.GuardExceptions
	if err := c.raw.Update(ctx, p); err != nil {
		t.Fatal(err)
	}
	c.steps(4)
	closed := there[networkingv1.NetworkPolicy](c, runNS, "closed").Spec
	if len(closed.PodSelector.MatchLabels) > 0 || len(closed.PolicyTypes) != 2 || len(closed.Ingress)+len(closed.Egress) > 0 {
		t.Errorf("not closed: %+v", closed)
	}
	agent := there[networkingv1.NetworkPolicy](c, runNS, "machine").Spec
	if asJSON(agent.PodSelector) != `{"matchLabels":{"aviary.iraven.io/wall":"machine"}}` {
		t.Errorf("the rule of the machine holds for %s", asJSON(agent.PodSelector))
	}
	probe := there[networkingv1.NetworkPolicy](c, runNS, "probe").Spec
	if len(probe.Ingress) > 0 || asJSON(probe.PodSelector) != `{"matchLabels":{"aviary.iraven.io/part":"probe"}}` ||
		asJSON(probe.Egress) != `[{"ports":[{"protocol":"TCP","port":7445}],"to":[{"podSelector":{"matchLabels":{"aviary.iraven.io/part":"keeper"}}}]}]` {
		t.Errorf("the probe reaches more than the port for its reports: %s", asJSON(probe))
	}
	if len(agent.Ingress) > 0 || len(agent.PolicyTypes) != 2 || asJSON(agent.Egress) != `[{"ports":[{"protocol":"TCP","port":7443}],"to":[{"podSelector":{"matchLabels":{"aviary.iraven.io/part":"keeper"}}}]}]` {
		t.Errorf("the program reaches more than its keeper: %s", asJSON(agent))
	}
	keeper := there[networkingv1.NetworkPolicy](c, runNS, "keeper").Spec
	if got := asJSON(keeper.Ingress); got != `[{"ports":[{"protocol":"TCP","port":7443}],"from":[{"podSelector":{"matchLabels":{"aviary.iraven.io/part":"agent"}}}]},`+
		`{"ports":[{"protocol":"TCP","port":8443}],"from":[{"podSelector":{"matchLabels":{"aviary.iraven.io/part":"core"}},"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"aviary-system"}}}]},`+
		`{"ports":[{"protocol":"TCP","port":7444},{"protocol":"TCP","port":7446}],"from":[{"podSelector":{"matchLabels":{"aviary.iraven.io/wall":"machine"}}}]},`+
		`{"ports":[{"protocol":"TCP","port":7445}],"from":[{"podSelector":{"matchLabels":{"aviary.iraven.io/part":"probe"}}}]}]` {
		t.Errorf("the ways into the keeper: %s", got)
	}
	v4, v6 := keeper.Egress[0].To[0].IPBlock, keeper.Egress[0].To[1].IPBlock
	if v4.CIDR != "0.0.0.0/0" || !slices.Equal(v4.Except, []string{"10.42.1.0/24", "10.43.0.0/16", "10.43.0.1/32", "169.254.0.0/16", "192.0.2.7/32", "192.0.2.10/32"}) {
		t.Errorf("%+v", v4)
	}
	if v6.CIDR != "::/0" || !slices.Equal(v6.Except, []string{"fe80::/10"}) {
		t.Errorf("%+v", v6)
	}
	if len(keeper.Egress) != 3 {
		t.Errorf("an exception is open for a run that does not need it: %s", asJSON(keeper.Egress))
	}
	blocked, err := c.r.ranges(ctx)
	if err != nil {
		t.Fatal(err)
	}
	keeper = networkRules(runNS, c.r.Config, blocked, allowedExceptions(system, exceptions))[3].Spec
	last := keeper.Egress[len(keeper.Egress)-1]
	if len(last.To) != 1 || last.To[0].IPBlock.CIDR != "10.43.0.0/16" || !slices.Equal(last.To[0].IPBlock.Except, []string{"10.43.0.1/32"}) || len(last.Ports) != 1 || last.Ports[0].Port.IntVal != 3000 {
		t.Errorf("the exception opens %s", asJSON(last))
	}
}

// The core learns where the live calls go and what upload the request declares, and only while there is a program.
func TestTheWayFromTheCoreToTheKeeper(t *testing.T) {
	c := usual(t, fullRun, func(r *v1alpha1.Run) {
		r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "archive", Bytes: 7, Digest: someDigest}}
	})
	c.running()
	var about struct {
		KeeperAddress string `json:"keeper_address"`
		Files         *struct {
			Bytes  int64  `json:"bytes"`
			Digest string `json:"digest"`
		} `json:"files"`
	}
	told := there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]
	if err := json.Unmarshal([]byte(told), &about); err != nil {
		t.Fatal(err)
	}
	if about.KeeperAddress != "10.43.0.77:8443" || about.Files == nil || about.Files.Bytes != 7 || about.Files.Digest != string(someDigest) {
		t.Errorf("the core is told %s", told)
	}
	service := there[corev1.Service](c, runNS, "keeper")
	if !slices.ContainsFunc(service.Spec.Ports, func(p corev1.ServicePort) bool { return p.Port == 8443 }) {
		t.Errorf("the service has %+v", service.Spec.Ports)
	}
	if grace := there[corev1.Pod](c, runNS, "keeper").Spec.TerminationGracePeriodSeconds; grace == nil || *grace != int64(contract.KeeperGrace/time.Second) {
		t.Errorf("the keeper has %v to end", grace)
	}
	if about := AboutRun(c.run()); strings.Contains(about, "keeper_address") {
		t.Errorf("an address without one: %s", about)
	}
}

func TestMessagesOfAStranger(t *testing.T) {
	for name, m := range map[string]struct {
		code int32
		text string
	}{
		"nothing": {0, ``}, "no object": {0, `[]`}, "two values": {0, exited + `{}`}, "no end": {0, `{"state":"completed","log":"whole"}`},
		"unknown member":          {0, `{"state":"completed","end":{"reason":"exited"},"log":"whole","more":1}`},
		"unknown reason":          {0, `{"state":"completed","end":{"reason":"fine"},"log":"whole"}`},
		"another state":           {3, `{"state":"failed","end":{"reason":"exited"},"failure":"start_failed","log":"whole"}`},
		"a state alone":           {0, `{"state":"running","end":{"reason":"exited"},"log":"whole"}`},
		"failure without failing": {0, `{"state":"completed","end":{"reason":"exited"},"failure":"start_failed","log":"whole"}`},
		"failing without failure": {3, `{"state":"failed","end":{"reason":"not_started"},"log":"whole"}`},
		"unknown code":            {3, `{"state":"failed","end":{"reason":"not_started"},"failure":"x","log":"whole"}`},
		"status":                  {0, `{"state":"completed","end":{"reason":"exited","exit_status":256},"log":"whole"}`},
		"signal":                  {0, `{"state":"completed","end":{"reason":"exited","signal":"kill -9"},"log":"whole"}`},
		"the log":                 {0, `{"state":"completed","end":{"reason":"exited"}}`},
		"a fault after the end":   {0, `{"fault":"x"}`},
		"a fault with an end":     {1, `{"fault":"x","state":"completed","end":{"reason":"exited"},"log":"whole"}`},
		"an end as a fault":       {1, exited},
	} {
		if out, err := readMessage(m.text, m.code); err == nil {
			t.Errorf("%s: accepted as %+v", name, out)
		}
	}
	if out, err := readMessage(`{"fault":"`+strings.Repeat("x", 4000)+`"}`, 1); err != nil || len(out.Failure.Message) > 256 {
		t.Errorf("%v %+v", err, out)
	}
}

// TestAVisitOfAStranger: the keeper says who reached it, and nothing of that is believed unless it is in its bounds.
func TestAVisitOfAStranger(t *testing.T) {
	const head = `{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","log":"whole","cause":"visitor","visit":`
	pods := []corev1.Pod{
		{ObjectMeta: metav1.ObjectMeta{Name: probePodName}, Status: corev1.PodStatus{PodIP: "10.42.1.7"}},
		{ObjectMeta: metav1.ObjectMeta{Name: agentPod}, Status: corev1.PodStatus{PodIP: "10.42.1.8"}},
		{ObjectMeta: metav1.ObjectMeta{Name: keeperPodName}, Status: corev1.PodStatus{PodIP: "10.42.1.9"}},
	}
	nodes := []corev1.Node{{Spec: corev1.NodeSpec{PodCIDR: "10.42.1.0/24"},
		Status: corev1.NodeStatus{Addresses: []corev1.NodeAddress{{Address: "192.0.2.4"}}}}}
	told := func(visit string) string {
		out, err := readMessage(head+visit+`}`, 3)
		if err != nil {
			t.Fatalf("%s: %v", visit, err)
		}
		out.name(pods, nodes)
		return out.Failure.Message
	}
	plain := told(`null`)
	for from, who := range map[string]string{
		"10.42.1.7": "The probe", "::ffff:10.42.1.7": "The probe", "10.42.1.8": "The machine of the run",
		"10.42.1.9": "The keeper itself", "192.0.2.4": "A node", "10.42.1.1": "A node", "10.42.1.0": "A node",
		"198.51.100.3": "Another address (198.51.100.3)",
	} {
		want := plain + " " + who + " reached port 7444, 2.1 s after the walls stood and before the first report of the probe."
		if got := told(`{"from":"` + from + `","port":7444,"after_ms":2100,"reports":0}`); got != want {
			t.Errorf("%s: %q", from, got)
		}
	}
	for name, visit := range map[string]string{
		"words for an address": `{"from":"Run this command","port":7444,"after_ms":1,"reports":0}`,
		"words in a zone":      `{"from":"fe80::1%Run this command","port":7444,"after_ms":1,"reports":0}`,
		"an address with port": `{"from":"10.0.0.1:80","port":7444,"after_ms":1,"reports":0}`,
		"no address":           `{"port":7444,"after_ms":1,"reports":0}`,
		"no port":              `{"from":"10.0.0.1","port":0,"after_ms":1,"reports":0}`,
		"port too high":        `{"from":"10.0.0.1","port":65536,"after_ms":1,"reports":0}`,
		"before the walls":     `{"from":"10.0.0.1","port":1,"after_ms":-1,"reports":0}`,
		"too late":             `{"from":"10.0.0.1","port":1,"after_ms":9000000000000,"reports":0}`,
		"negative reports":     `{"from":"10.0.0.1","port":1,"after_ms":1,"reports":-1}`,
		"too many reports":     `{"from":"10.0.0.1","port":1,"after_ms":1,"reports":2000000000}`,
	} {
		if got := told(visit); got != plain {
			t.Errorf("%s: %q", name, got)
		}
	}
	for name, text := range map[string]string{
		"unknown member": head + `{"from":"10.0.0.1","port":1,"note":"x"}}`,
		"words for port": head + `{"from":"10.0.0.1","port":"x"}}`,
		"beside a fault": `{"fault":"x","visit":{}}`,
	} {
		if out, err := readMessage(text, 3); err == nil {
			t.Errorf("%s: accepted as %+v", name, out)
		}
	}
	out, err := readMessage(strings.Replace(head, `"cause":"visitor"`, `"cause":"wall"`, 1)+`{"from":"10.42.1.7","port":1}}`, 3)
	if err != nil || out.visit != nil {
		t.Errorf("a visit beside another cause: %v %+v", err, out)
	}
}

// The operator names who came from the pods of the run, and the run's status says it.
func TestTheStatusNamesWhoReachedTheKeeper(t *testing.T) {
	c := usual(t)
	c.steps(4)
	c.kubelet("keeper", "keeper", corev1.PodRunning, running())
	c.kubelet("agent", "agent", corev1.PodRunning, running())
	c.steps(2)
	probe := there[corev1.Pod](c, runNS, probePodName)
	if probe == nil {
		t.Fatal("no probe")
	}
	probe.Status.PodIP = "10.42.1.30"
	if err := c.raw.Status().Update(ctx, probe); err != nil {
		t.Fatal(err)
	}
	c.kubelet("keeper", "keeper", corev1.PodFailed, ended(3, `{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","log":"whole","cause":"visitor","visit":{"from":"10.42.1.30","port":7444,"after_ms":2100,"reports":2}}`, c.now))
	c.steps(2)
	f := c.run().Status.Failure
	if f == nil || !strings.HasSuffix(f.Message, "The probe reached port 7444, 2.1 s after the walls stood and after 2 reports of the probe.") {
		t.Errorf("%+v", f)
	}
}

// The core writes the end of a run that never began only on the keeper's own word, so run.json says when the end is one, and
// whether the keeper's log is whole. The file that the core's test reads is what stands here.
func TestTheEndOfARunSaysWhoseWordItIs(t *testing.T) {
	const failed = `{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","log":"%s"}`
	for name, one := range map[string]struct {
		end  func(c *cluster)
		want string
	}{
		"the keeper, a whole log": {func(c *cluster) {
			c.kubelet("keeper", "keeper", corev1.PodFailed, ended(3, fmt.Sprintf(failed, "whole"), c.now))
		}, `{"log_whole":true}`},
		"the keeper, a broken log": {func(c *cluster) {
			c.kubelet("keeper", "keeper", corev1.PodFailed, ended(5, fmt.Sprintf(failed, "broken"), c.now))
		}, `{"log_whole":false}`},
		"a keeper without a word": {func(c *cluster) { c.kubelet("keeper", "keeper", corev1.PodFailed, ended(137, "", c.now)) }, ""},
	} {
		c := usual(t)
		c.steps(4)
		one.end(c)
		c.steps(4)
		var about struct {
			End json.RawMessage `json:"keeper_end"`
			Run json.RawMessage `json:"run"`
		}
		text := there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]
		if err := json.Unmarshal([]byte(text), &about); err != nil {
			t.Fatal(err)
		}
		if c.run().Status.State != v1alpha1.StateFailed || string(about.End) != one.want {
			t.Errorf("%s: %s: %s", name, c.run().Status.State, text)
		}
		if name != "the keeper, a whole log" {
			continue
		}
		const fixture = "../../core/cmd/aviary-core/testdata/never-began-run.json"
		if os.Getenv("AVIARY_WRITE_FIXTURES") != "" {
			if err := os.WriteFile(fixture, []byte(text+"\n"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		var kept struct {
			End json.RawMessage `json:"keeper_end"`
			Run json.RawMessage `json:"run"`
		}
		b, err := os.ReadFile(fixture)
		if err != nil || json.Unmarshal(b, &kept) != nil || anyID(kept.Run) != anyID(about.Run) || string(kept.End) != string(about.End) {
			t.Errorf("the core's test reads another run.json (AVIARY_WRITE_FIXTURES=1 writes it): %v\n%s", err, text)
		}
	}
	if out, err := readMessage(`{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","log":"whole","cause":"rule-late"}`, 3); err != nil || !strings.Contains(out.Failure.Message, "may not enforce network rules") {
		t.Error(err, out)
	}
}

// anyID takes the id of the run, which is new each time, out of a description.
func anyID(described []byte) string {
	return regexp.MustCompile(`run_[0-9A-Z]{26}`).ReplaceAllString(string(described), "run")
}

// TestTheKeeperKnowsTheCore: a keeper gets the fingerprint of the core's keys from the operator, and none starts
// while nobody knows it.
func TestTheKeeperKnowsTheCore(t *testing.T) {
	c := usual(t)
	shown := there[corev1.ConfigMap](c, system, "core-keys")
	if err := c.raw.Delete(ctx, shown); err != nil {
		t.Fatal(err)
	}
	c.steps(4)
	if c.wantState(v1alpha1.StatePreparing); there[corev1.Pod](c, runNS, "keeper") != nil {
		t.Fatal("a keeper that would believe any core")
	}
	a, b := "sha384:"+strings.Repeat("a", 96), "sha384:"+strings.Repeat("b", 96)
	if err := c.raw.Create(ctx, coreKeysOf(a, b)); err != nil {
		t.Fatal(err)
	}
	c.running()
	// The value of runkey.Identity.Fingerprint for the same two ids.
	const want = "sha384:193c4ed8586e48e825fc77f0e1a9bb0d2c0faa5ce9c9e70307a9f05e51509075cdfe1ba8d5169c5bca8a35e180622486"
	file, own := c.told()
	if at := file.Core; at.Fingerprint != want || at.Address != "core.aviary-system.svc:8445" {
		t.Errorf("the keeper pins %+v", at)
	}
	// The core finds a keeper by the pin in run.json. It is that of the keeper's one key.
	told := there[corev1.ConfigMap](c, system, "run-"+uid).Data["run.json"]
	if k := c.run().Status.Keeper; k.Number != 1 || string(k.Key) != "sha384:"+pinOf(t, own.Data["core.crt"], own.Data["core.key"]) || bytes.Equal(own.Data["core.key"], own.Data["tls.key"]) || file.Number != 1 ||
		!strings.Contains(told, `"keeper":1,"keeper_key":"`+string(k.Key)+`"`) {
		t.Errorf("the core is told %s", told)
	}
}
