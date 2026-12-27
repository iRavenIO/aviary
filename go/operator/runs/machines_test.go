package runs

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	nodev1 "k8s.io/api/node/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// policyIs changes the ClusterPolicy and what the check wrote into it.
func (c *cluster) policyIs(change func(*v1alpha1.ClusterPolicy)) {
	c.t.Helper()
	p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
	change(p)
	status := p.Status
	if err := c.raw.Update(ctx, p); err != nil {
		c.t.Fatal(err)
	}
	p.Status = status
	if err := c.raw.Status().Update(ctx, p); err != nil {
		c.t.Fatal(err)
	}
}

// refused runs the loop and looks after each pass: no pod of the run is made, also none that goes again.
func (c *cluster) refused(says string) {
	c.t.Helper()
	for range 4 {
		c.step()
		if there[corev1.Pod](c, runNS, "keeper") != nil || there[corev1.Pod](c, runNS, "agent") != nil {
			c.t.Fatal("a pod was made for a refused run")
		}
	}
	s := c.run().Status
	if f := s.Failure; s.State != v1alpha1.StateFailed || f == nil || !strings.Contains(f.Message, says) {
		c.t.Errorf("not refused for %q: %s %+v", says, s.State, s.Failure)
	}
}

func TestNoVMWithoutANodeThatPassed(t *testing.T) {
	report := func(change func(*v1alpha1.NodeReport)) func(*v1alpha1.ClusterPolicy) {
		return func(p *v1alpha1.ClusterPolicy) { change(&p.Status.Nodes[0]) }
	}
	for name, w := range map[string]struct {
		change func(*v1alpha1.ClusterPolicy)
		says   string
	}{
		"no node was checked":            {func(p *v1alpha1.ClusterPolicy) { p.Status.Nodes = nil }, "No node was checked yet"},
		"a node that did not pass":       {report(func(n *v1alpha1.NodeReport) { n.Ready, n.Reason = false, "no VM there" }), "no VM there"},
		"an old report":                  {report(func(n *v1alpha1.NodeReport) { n.Time = metav1.Time{Time: n.Time.Add(-4 * time.Hour)} }), "too old"},
		"a node that came up again":      {report(func(n *v1alpha1.NodeReport) { n.BootID = "other" }), "changed since"},
		"a report for another class":     {report(func(n *v1alpha1.NodeReport) { n.RuntimeClass = "other" }), "No node passed"},
		"an image with no processor":     {func(p *v1alpha1.ClusterPolicy) { p.Spec.Images[0].Architectures = nil }, "names no architectures"},
		"an image for another processor": {func(p *v1alpha1.ClusterPolicy) { p.Spec.Images[0].Architectures = []v1alpha1.Architecture{"arm64"} }, "has no amd64"},
		"a machine that no node holds":   {func(p *v1alpha1.ClusterPolicy) { p.Spec.Machine.Memory.Set(1 << 40) }, "large enough"},
	} {
		t.Run(name, func(t *testing.T) {
			c := usual(t)
			c.policyIs(w.change)
			c.refused(w.says)
		})
	}
}

// A ClusterPolicy that offers vm alone gives no run anything less.
func TestAContainerWherePolicyOffersVMAlone(t *testing.T) {
	c := usual(t, func(r *v1alpha1.Run) { r.Spec.Level = v1alpha1.LevelContainer })
	c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.Levels = p.Spec.Levels[:1] })
	c.refused(`does not allow the level "container"`)
}

func TestRootIsForTheLevelVMAndThePolicy(t *testing.T) {
	root := func(level v1alpha1.Level) func(*v1alpha1.Run) {
		return func(r *v1alpha1.Run) {
			r.Spec.Level, r.Spec.Settings = level, map[string]apiextensionsv1.JSON{"run.guest.user": {Raw: []byte(`"root"`)}}
		}
	}
	for name, w := range map[string]struct {
		level v1alpha1.Level
		mode  v1alpha1.RootMode
		says  string
	}{
		"below vm":       {v1alpha1.LevelContainer, v1alpha1.RootAllow, "only at the level"},
		"no word of it":  {v1alpha1.LevelVM, "", "gives no root"},
		"never":          {v1alpha1.LevelVM, v1alpha1.RootNever, "gives no root"},
		"a person first": {v1alpha1.LevelVM, v1alpha1.RootAsk, "cannot ask one yet"},
	} {
		t.Run(name, func(t *testing.T) {
			c := usual(t, root(w.level))
			c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.Root = w.mode })
			c.refused(w.says)
		})
	}
	t.Run("allowed", func(t *testing.T) {
		c := usual(t, root(v1alpha1.LevelVM))
		c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.Root = v1alpha1.RootAllow })
		c.steps(4)
		told, _ := c.told()
		agent := there[corev1.Pod](c, runNS, "agent")
		if agent == nil || !told.Root || told.Isolation == nil || told.Isolation.RuntimeClass != "kata" {
			t.Fatalf("%+v", c.run().Status)
		}
		s := agent.Spec.Containers[0].SecurityContext
		if !slices.Contains(s.Capabilities.Add, "DAC_OVERRIDE") || slices.Contains(s.Capabilities.Add, "SYS_ADMIN") || *s.Privileged || *s.ReadOnlyRootFilesystem ||
			agent.Spec.HostNetwork || agent.Spec.HostPID || slices.ContainsFunc(agent.Spec.Volumes, func(v corev1.Volume) bool { return v.HostPath != nil }) {
			t.Errorf("the machine of root: %+v", s)
		}
		// No program of the image is started by the kubelet: root could have changed it.
		if x := agent.Spec.Containers[0]; x.StartupProbe != nil || x.ReadinessProbe != nil || x.LivenessProbe != nil || x.Lifecycle != nil {
			t.Errorf("the machine of root is asked by the kubelet: %+v %+v", x.StartupProbe, x.ReadinessProbe)
		}
	})
}

// The machine of a run at vm that lost its RuntimeClass or its nodes ends the run.
func TestAMachineThatWasChanged(t *testing.T) {
	for name, change := range map[string]func(*corev1.Pod){
		"the class is gone":  func(p *corev1.Pod) { p.Spec.RuntimeClassName = nil },
		"another class":      func(p *corev1.Pod) { p.Spec.RuntimeClassName = to("runc") },
		"the nodes are gone": func(p *corev1.Pod) { p.Spec.Affinity = nil },
		"another node":       func(p *corev1.Pod) { p.Spec.NodeName = "n2" },
	} {
		t.Run(name, func(t *testing.T) {
			c := usual(t)
			c.steps(4)
			agent := there[corev1.Pod](c, runNS, "agent")
			change(agent)
			if err := c.raw.Update(ctx, agent); err != nil {
				t.Fatal(err)
			}
			c.steps(2)
			if s := c.run().Status; s.State != v1alpha1.StateFailed || s.Failure == nil || !strings.Contains(s.Failure.Message, "The machine of the run") {
				t.Errorf("%s %+v", s.State, s.Failure)
			}
		})
	}
}

// The class goes away between the run and its machine.
func TestAClassThatGoesAway(t *testing.T) {
	c := usual(t)
	c.steps(2)
	if there[corev1.Pod](c, runNS, "keeper") == nil || there[corev1.Pod](c, runNS, "agent") != nil {
		t.Fatal("the test needs the moment between the two pods")
	}
	if err := c.raw.Delete(ctx, &nodev1.RuntimeClass{ObjectMeta: metav1.ObjectMeta{Name: "kata"}}); err != nil {
		t.Fatal(err)
	}
	c.steps(3)
	if s := c.run().Status; s.State != v1alpha1.StateFailed || there[corev1.Pod](c, runNS, "agent") != nil {
		t.Errorf("%s %+v", s.State, s.Failure)
	}
}

func TestTheCheckOfTheNodes(t *testing.T) {
	const check = "aviary-check"
	for name, w := range map[string]struct {
		said  string
		ready bool
		says  string
	}{
		"a kernel of its own":  {`{"kernel":"6.18.0-guest","boot_id":"boot-guest"}`, true, "sees the kernel"},
		"the kernel of a node": {`{"kernel":"6.18.0-guest","boot_id":"boot-n1"}`, false, "no virtual machine"},
		"the same release":     {`{"kernel":"6.1.0","boot_id":"boot-guest"}`, false, "same kernel"},
		"nothing":              {``, false, "did not say"},
	} {
		t.Run(name, func(t *testing.T) {
			c := usual(t)
			c.r.Config.CheckNamespace = check
			c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Status.Nodes = nil })
			look := func() []v1alpha1.NodeReport {
				if _, err := (&Place{c.r}).Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: "aviary"}}); err != nil {
					t.Fatal(err)
				}
				return there[v1alpha1.ClusterPolicy](c, "", "aviary").Status.Nodes
			}
			probes := func() []corev1.Pod {
				var all corev1.PodList
				if err := c.raw.List(ctx, &all, client.InNamespace(check)); err != nil {
					t.Fatal(err)
				}
				return all.Items
			}
			if got := look(); len(got) != 0 || len(probes()) != 1 {
				t.Fatalf("%+v, %d probes", got, len(probes()))
			}
			p := probes()[0]
			s := p.Spec.Containers[0].SecurityContext
			if *p.Spec.RuntimeClassName != "kata" || *p.Spec.AutomountServiceAccountToken || p.Spec.HostNetwork || p.Spec.HostPID || len(p.Spec.Volumes) != 0 ||
				*s.Privileged || *s.RunAsUser == 0 || len(s.Capabilities.Add) != 0 || p.Spec.ActiveDeadlineSeconds == nil || p.Spec.Containers[0].Resources.Limits.Cpu().IsZero() {
				t.Errorf("the probe: %+v", p.Spec)
			}
			p.CreationTimestamp = metav1.Time{Time: c.now}
			p.Status.ContainerStatuses = []corev1.ContainerStatus{{Name: "check", State: corev1.ContainerState{
				Terminated: &corev1.ContainerStateTerminated{Message: w.said}}}}
			if err := c.raw.Status().Update(ctx, &p); err != nil {
				t.Fatal(err)
			}
			got := look()
			if len(got) != 1 || got[0].Ready != w.ready || !strings.Contains(got[0].Reason, w.says) || len(probes()) != 0 {
				t.Errorf("%+v, %d probes left", got, len(probes()))
			}
			if look(); len(probes()) != 0 {
				t.Error("a node is looked at again within the hour")
			}
		})
	}
}

// quota refuses every pod of the check, as a quota of the namespace would.
type quota struct{ client.Client }

func (q quota) Create(ctx context.Context, o client.Object, opts ...client.CreateOption) error {
	if o.GetNamespace() == "aviary-check" {
		return errors.New("exceeded quota")
	}
	return q.Client.Create(ctx, o, opts...)
}

// checking is a cluster whose check of the nodes is on and has seen nothing yet.
func checking(t *testing.T) (*cluster, func() []v1alpha1.NodeReport, func() []corev1.Pod) {
	c := usual(t)
	c.r.Config.CheckNamespace = "aviary-check"
	c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Status.Nodes = nil })
	look := func() []v1alpha1.NodeReport {
		c.t.Helper()
		if _, err := (&Place{c.r}).Reconcile(ctx, ctrl.Request{NamespacedName: types.NamespacedName{Name: "aviary"}}); err != nil {
			t.Fatal(err)
		}
		return there[v1alpha1.ClusterPolicy](c, "", "aviary").Status.Nodes
	}
	probes := func() []corev1.Pod {
		var all corev1.PodList
		if err := c.raw.List(ctx, &all, client.InNamespace("aviary-check")); err != nil {
			t.Fatal(err)
		}
		return all.Items
	}
	return c, look, probes
}

// answer is what a kubelet would write: the probe ended and said this.
func (c *cluster) answer(p corev1.Pod, said string) {
	c.t.Helper()
	p.CreationTimestamp = metav1.Time{Time: c.now}
	p.Status.ContainerStatuses = []corev1.ContainerStatus{{Name: "check", State: corev1.ContainerState{
		Terminated: &corev1.ContainerStateTerminated{Message: said}}}}
	if err := c.raw.Status().Update(ctx, &p); err != nil {
		c.t.Fatal(err)
	}
}

const apart = `{"kernel":"6.18.0-guest","boot_id":"boot-guest"}`

func TestAProbeThatTheClusterRefusesKeepsNothingElseBack(t *testing.T) {
	c, look, _ := checking(t)
	c.r.Client = quota{c.r.Client}
	got := look()
	s := there[v1alpha1.ClusterPolicy](c, "", "aviary").Status
	if len(got) != 1 || got[0].Ready || !strings.Contains(got[0].Reason, "exceeded quota") || len(s.Levels) != 2 || s.MaxRuns == 0 || len(s.CoreKeys) != 2 {
		t.Errorf("%+v", s)
	}
}

func TestAReportThatStillHoldsOutlivesAFaultOfTheAPI(t *testing.T) {
	c, look, probes := checking(t)
	look()
	c.answer(probes()[0], apart)
	if got := look(); !got[0].Ready {
		t.Fatalf("%+v", got)
	}
	if err := c.raw.DeleteAllOf(ctx, &corev1.Pod{}, client.InNamespace("aviary-check")); err != nil {
		t.Fatal(err)
	}
	c.r.Client = quota{c.r.Client}
	c.now = c.now.Add(checkEvery + time.Minute)
	if got := look(); !got[0].Ready || !strings.Contains(got[0].Reason, "exceeded quota") {
		t.Errorf("a report that holds: %+v", got)
	}
	c.now = c.now.Add(reportLimit)
	if got := look(); got[0].Ready {
		t.Errorf("a report that is too old: %+v", got)
	}
}

func TestANodeThatIsReadyAgainIsLookedAtAgain(t *testing.T) {
	c, look, probes := checking(t)
	look()
	c.answer(probes()[0], apart)
	if got := look(); !got[0].Ready {
		t.Fatalf("%+v", got)
	}
	cordon := func(on bool) {
		n := there[corev1.Node](c, "", "n1")
		n.Spec.Unschedulable = on
		if err := c.raw.Update(ctx, n); err != nil {
			t.Fatal(err)
		}
	}
	cordon(true)
	if got := look(); got[0].Ready || len(probes()) != 0 {
		t.Fatalf("cordoned: %+v", got)
	}
	cordon(false)
	if look(); len(probes()) != 1 {
		t.Error("the node is not looked at again")
	}
}

func TestWhatAChangedProbeSaysIsNotBelieved(t *testing.T) {
	for name, change := range map[string]func(*corev1.Pod){
		"another class": func(p *corev1.Pod) { p.Spec.RuntimeClassName = to("runc") },
		"another node":  func(p *corev1.Pod) { p.Spec.NodeName = "n2" },
		"any node":      func(p *corev1.Pod) { p.Spec.Affinity = nil },
		"another image": func(p *corev1.Pod) { p.Spec.Containers[0].Image = "mirror/other" },
		"an owner": func(p *corev1.Pod) {
			p.OwnerReferences = []metav1.OwnerReference{{APIVersion: "v1", Kind: "Pod", Name: "x", UID: "y"}}
		},
	} {
		t.Run(name, func(t *testing.T) {
			c, look, probes := checking(t)
			look()
			p := probes()[0]
			change(&p)
			if err := c.raw.Update(ctx, &p); err != nil {
				t.Fatal(err)
			}
			c.answer(probes()[0], apart)
			if got := look(); len(got) != 1 || got[0].Ready || !strings.Contains(got[0].Reason, "not checked") {
				t.Errorf("%+v", got)
			}
		})
	}
}

func TestANodeWithoutABootIDIsNotReady(t *testing.T) {
	c, look, probes := checking(t)
	n := there[corev1.Node](c, "", "n1")
	n.Status.NodeInfo.BootID = ""
	if err := c.raw.Status().Update(ctx, n); err != nil {
		t.Fatal(err)
	}
	if got := look(); len(got) != 1 || got[0].Ready || !strings.Contains(got[0].Reason, "does not say which kernel") || len(probes()) != 0 {
		t.Errorf("%+v", got)
	}
}

// A run waits for a report that is only old, and goes on when the look is over.
func TestARunWaitsForTheNextLook(t *testing.T) {
	c, look, probes := checking(t)
	look()
	c.answer(probes()[0], apart)
	look()
	c.now = c.now.Add(4 * time.Hour)
	run := c.run()
	run.CreationTimestamp = metav1.Time{Time: c.now}
	if err := c.raw.Update(ctx, run); err != nil {
		t.Fatal(err)
	}
	c.steps(3)
	if s := c.run().Status; s.State == v1alpha1.StateFailed || there[corev1.Pod](c, runNS, "keeper") != nil {
		t.Fatalf("%s %+v", s.State, s.Failure)
	}
	look() // a new probe
	c.answer(probes()[0], apart)
	look()
	c.steps(3)
	if there[corev1.Pod](c, runNS, "keeper") == nil {
		t.Errorf("%+v", c.run().Status)
	}
}

// The namespace of the check carries the label of the chart's namespaces and takes no place of a run.
func TestTheCheckTakesNoPlaceOfARun(t *testing.T) {
	c := usual(t)
	c.r.Config.MaxRuns = 1
	if err := c.raw.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "aviary-check", Labels: map[string]string{ManagedLabel: ManagedRun}}}); err != nil {
		t.Fatal(err)
	}
	c.steps(2)
	if there[corev1.Pod](c, runNS, "keeper") == nil {
		t.Errorf("%+v", c.run().Status)
	}
}
