//go:build envtest

package runs

import (
	"context"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/internal/rendered"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	corev1 "k8s.io/api/core/v1"
	nodev1 "k8s.io/api/node/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
)

// TestAgainstAnAPIServer starts an API server and etcd on this machine, with the kinds, the rights and the
// rules of the chart. KUBEBUILDER_ASSETS names the folder of the two programs. There is no kubelet, so no
// pod ever starts.
func TestAgainstAnAPIServer(t *testing.T) {
	never := false // whatever USE_EXISTING_CLUSTER says: never the cluster of a kubeconfig
	env := &envtest.Environment{UseExistingCluster: &never, CRDDirectoryPaths: []string{"../../../chart/files/crds"}, ErrorIfCRDPathMissing: true}
	env.ControlPlane.GetAPIServer().Configure().Set("authorization-mode", "RBAC")
	admin, err := env.Start()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = env.Stop() }()
	scheme, err := Scheme()
	if err != nil {
		t.Fatal(err)
	}
	as := func(name string, groups ...string) client.Client {
		cfg := rest.CopyConfig(admin)
		if name != "" {
			cfg.Impersonate = rest.ImpersonationConfig{UserName: name, Groups: append(groups, "system:authenticated")}
		}
		c, err := client.New(cfg, client.Options{Scheme: scheme})
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	root := as("")
	for _, o := range []client.Object{
		&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: system}}, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: "team"}},
		&nodev1.RuntimeClass{ObjectMeta: metav1.ObjectMeta{Name: "kata"}, Handler: "kata"}, usualPolicy(),
	} {
		if err := root.Create(ctx, o); err != nil {
			t.Fatal(err)
		}
	}
	for _, u := range rendered.Chart(t) {
		switch u.GetKind() {
		case "CustomResourceDefinition", "ClusterPolicy", "Job", "Deployment": // the policy is the one made above
			continue
		}
		if err := root.Create(ctx, u); err != nil {
			t.Fatalf("%s %s: %v", u.GetKind(), u.GetName(), err)
		}
	}

	operator := as("system:serviceaccount:"+system+":aviary-operator", "system:serviceaccounts")
	guard := &Guard{Client: operator, Live: operator, System: system, Now: time.Now}
	for i := 0; ; i++ { // an API server takes a moment to know a new policy
		// A Run is taken only a minute after the rule was made.
		var from time.Time
		if from, err = guard.Check(ctx); err == nil && time.Now().After(from) {
			break
		}
		if i == 150 {
			t.Fatal(err)
		}
		time.Sleep(time.Second)
	}

	forged := usualRun(func(r *v1alpha1.Run) { r.UID, r.Spec.CreatedBy = "", "somebody-else" })
	forged.CreationTimestamp = metav1.Time{}
	if err := root.Create(ctx, forged); err == nil || !strings.Contains(err.Error(), "not the name of the caller") {
		t.Fatalf("a forged creator: %v", err)
	}
	run := usualRun(func(r *v1alpha1.Run) { r.UID, r.Spec.CreatedBy = "", "admin" })
	run.CreationTimestamp = metav1.Time{}
	if err := root.Create(ctx, run); err != nil {
		t.Fatal(err)
	}
	changed := run.DeepCopy()
	changed.Spec.Program.Argv[0] = "other"
	if err := root.Update(ctx, changed); err == nil {
		t.Error("the request of a run was changed")
	}
	if err := operator.Create(ctx, &corev1.Secret{ObjectMeta: meta("team", "x")}); !apierrors.IsForbidden(err) && !apierrors.IsInvalid(err) {
		t.Errorf("the operator wrote into a foreign namespace: %v", err)
	}

	if err := root.Create(ctx, coreKeysOf(someDigest, someDigest)); err != nil {
		t.Fatal(err)
	}
	core := &corev1.Pod{ObjectMeta: meta(system, "core-0"), Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "core", Image: "x"}}}}
	core.Labels = map[string]string{PartLabel: PartCore}
	if err := root.Create(ctx, core); err != nil {
		t.Fatal(err)
	}
	core.Status.Phase, core.Status.PodIP = corev1.PodRunning, "10.0.0.9"
	core.Status.PodIPs = []corev1.PodIP{{IP: "10.0.0.9"}}
	if err := root.Status().Update(ctx, core); err != nil {
		t.Fatal(err)
	}
	everybody := func(_ context.Context, asked []netcheck.Target) (out []netcheck.Confirmed) {
		for _, a := range asked {
			out = append(out, netcheck.Confirmed{Target: a, ConfirmedAt: time.Now()})
		}
		return out
	}
	node := &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "n1"}}
	if err := root.Create(ctx, node); err != nil {
		t.Fatal(err)
	}
	node.Spec.Taints = nil
	if err := root.Update(ctx, node); err != nil {
		t.Fatal(err)
	}
	node.Status = corev1.NodeStatus{NodeInfo: corev1.NodeSystemInfo{KernelVersion: "6.1.0", BootID: "boot-n1", Architecture: "amd64"},
		Allocatable: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("8"), corev1.ResourceMemory: resource.MustParse("16Gi")},
		Conditions:  []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}}}
	if err := root.Status().Update(ctx, node); err != nil {
		t.Fatal(err)
	}
	r := &Runs{Confirm: everybody, Client: operator, Live: operator, Now: time.Now, Holds: guard.Check, Version: func(context.Context) (string, error) { return "v1.33.0", nil }, Config: Config{
		APITarget: "10.0.0.1:443", System: system, KeeperImage: keeperI, MaxRuns: 4, CheckNamespace: "aviary-check", Ranges: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/24")}, APIServer: []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32")},
	}}
	// The check of the node, under the rules and the rights of the chart. A kubelet would run the probe.
	look := func() []v1alpha1.NodeReport {
		if _, err := (&Place{r}).Reconcile(ctx, ctrl.Request{NamespacedName: client.ObjectKey{Name: "aviary"}}); err != nil {
			t.Fatal(err)
		}
		p := &v1alpha1.ClusterPolicy{}
		if err := root.Get(ctx, client.ObjectKey{Name: "aviary"}, p); err != nil {
			t.Fatal(err)
		}
		return p.Status.Nodes
	}
	look()
	var probes corev1.PodList
	if err := root.List(ctx, &probes, client.InNamespace("aviary-check")); err != nil || len(probes.Items) != 1 {
		t.Fatalf("the probes: %d %v", len(probes.Items), err)
	}
	probe := &probes.Items[0]
	probe.Status.ContainerStatuses = []corev1.ContainerStatus{{Name: "check", Image: "x", ImageID: "x", State: corev1.ContainerState{
		Terminated: &corev1.ContainerStateTerminated{Message: `{"kernel":"6.18.0-guest","boot_id":"boot-guest"}`}}}}
	probe.Status.Phase = corev1.PodSucceeded
	if err := root.Status().Update(ctx, probe); err != nil {
		t.Fatal(err)
	}
	if got := look(); len(got) != 1 || !got[0].Ready {
		t.Fatalf("the report: %+v", got)
	}
	for range 5 {
		if _, err := r.Reconcile(ctx, ctrl.Request{NamespacedName: refName}); err != nil {
			t.Fatal(err)
		}
	}
	ns := NamespaceOf(string(run.UID))
	for _, name := range []string{"keeper", "agent"} {
		if err := root.Get(ctx, client.ObjectKey{Namespace: ns, Name: name}, &corev1.Pod{}); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}

	// Another run each: what is refused, and the class that goes away between the keeper and the machine.
	another := func(change func(*v1alpha1.Run), name string) *v1alpha1.Run {
		run := usualRun(change)
		run.Name, run.UID, run.Spec.CreatedBy, run.CreationTimestamp = name, "", "admin", metav1.Time{}
		if err := root.Create(ctx, run); err != nil {
			t.Fatal(err)
		}
		return run
	}
	reconcile := func(run *v1alpha1.Run, times int) *v1alpha1.Run {
		key := client.ObjectKeyFromObject(run)
		for range times {
			if _, err := r.Reconcile(ctx, ctrl.Request{NamespacedName: key}); err != nil {
				t.Fatal(err)
			}
		}
		if err := root.Get(ctx, key, run); err != nil {
			t.Fatal(err)
		}
		return run
	}
	refused := func(run *v1alpha1.Run, says string) {
		run = reconcile(run, 4)
		if f := run.Status.Failure; run.Status.State != v1alpha1.StateFailed || f == nil || !strings.Contains(f.Message, says) {
			t.Errorf("%s is not refused for %q: %+v", run.Name, says, run.Status)
		}
	}
	refused(another(func(r *v1alpha1.Run) {
		r.Spec.Level, r.Spec.Settings = v1alpha1.LevelContainer, map[string]apiextensionsv1.JSON{"run.guest.user": {Raw: []byte(`"root"`)}}
	}, "root-below"), "only at the level")

	late := another(func(*v1alpha1.Run) {}, "class-goes")
	reconcile(late, 1)
	for i := 0; i < 5; i++ {
		if err := root.Get(ctx, client.ObjectKey{Namespace: NamespaceOf(string(late.UID)), Name: "keeper"}, &corev1.Pod{}); err == nil {
			break
		}
		reconcile(late, 1)
	}
	if err := root.Delete(ctx, &nodev1.RuntimeClass{ObjectMeta: metav1.ObjectMeta{Name: "kata"}}); err != nil {
		t.Fatal(err)
	}
	refused(late, "RuntimeClass")
	if err := root.Get(ctx, client.ObjectKey{Namespace: NamespaceOf(string(late.UID)), Name: "agent"}, &corev1.Pod{}); err == nil {
		t.Error("a machine without its RuntimeClass")
	}
	refused(another(func(*v1alpha1.Run) {}, "no-class"), "does not have")

	// The policy offers vm alone: a run that asks for less gets nothing.
	policy := &v1alpha1.ClusterPolicy{}
	if err := root.Get(ctx, client.ObjectKey{Name: "aviary"}, policy); err != nil {
		t.Fatal(err)
	}
	policy.Spec.Levels = policy.Spec.Levels[:1]
	if err := root.Update(ctx, policy); err != nil {
		t.Fatal(err)
	}
	refused(another(func(r *v1alpha1.Run) { r.Spec.Level = v1alpha1.LevelContainer }, "container"), "does not allow the level")
}
