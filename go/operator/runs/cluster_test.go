package runs

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"net/netip"
	"slices"
	"strings"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/api/resource"

	corev1 "k8s.io/api/core/v1"
	discoveryv1 "k8s.io/api/discovery/v1"
	networkingv1 "k8s.io/api/networking/v1"
	nodev1 "k8s.io/api/node/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/internal/rendered"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
)

const (
	uid    = "0b1c2d3e-0000-4000-8000-000000000001"
	system = "aviary-system"
)

var (
	ctx     = context.Background()
	runNS   = NamespaceOf(uid)
	refName = types.NamespacedName{Namespace: "team", Name: "r"}
	keeperI = "registry.example.com/aviary/keeper@sha256:" + strings.Repeat("b", 64)
	agentI  = "registry.example.com/aviary/base@sha256:" + strings.Repeat("c", 64)
)

// cluster is a fake API server that gives the operator the rights of the chart and no others. The test
// itself writes through `raw`.
type cluster struct {
	t     *testing.T
	raw   client.WithWatch
	r     *Runs
	now   time.Time
	calls []string
	// fail, when set, may refuse a call as an API server in trouble does.
	fail func(call string) error
	// silent are the targets of the walls where nobody answers.
	silent []string
}

var plurals = map[string]string{
	"Run": "runs", "RunAccess": "runaccesses", "ClusterPolicy": "clusterpolicies", "Namespace": "namespaces",
	"Pod": "pods", "Secret": "secrets", "ConfigMap": "configmaps", "Service": "services", "Node": "nodes",
	"NetworkPolicy": "networkpolicies", "RuntimeClass": "runtimeclasses", "EndpointSlice": "endpointslices",
}

func newCluster(t *testing.T, objects ...client.Object) *cluster {
	t.Helper()
	scheme, err := Scheme()
	if err != nil {
		t.Fatal(err)
	}
	c := &cluster{t: t, now: time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)}
	c.raw = fake.NewClientBuilder().WithScheme(scheme).WithObjects(objects...).
		WithStatusSubresource(&v1alpha1.Run{}, &v1alpha1.ClusterPolicy{}).Build()

	list := rendered.Chart(t)
	everywhere := rendered.All[rbacv1.ClusterRole](t, list, "ClusterRole")["aviary"].Rules
	inSystem := rendered.All[rbacv1.Role](t, list, "Role")["aviary-operator"].Rules
	may := func(verb string, gvk schema.GroupVersionKind, sub, namespace, name string) error {
		resource := plurals[strings.TrimSuffix(gvk.Kind, "List")]
		if resource == "" {
			t.Fatalf("a kind the test does not know: %v", gvk)
		}
		if sub != "" {
			resource += "/" + sub
		}
		call := verb + " " + resource + " " + namespace + "/" + name
		c.calls = append(c.calls, call)
		if c.fail != nil {
			if err := c.fail(call); err != nil {
				return err
			}
		}
		allowed := func(rules []rbacv1.PolicyRule) bool {
			return slices.ContainsFunc(rules, func(r rbacv1.PolicyRule) bool {
				return slices.Contains(r.APIGroups, gvk.Group) && slices.Contains(r.Resources, resource) && slices.Contains(r.Verbs, verb) &&
					(len(r.ResourceNames) == 0 || slices.Contains(r.ResourceNames, name))
			})
		}
		// The owner of the namespace `team` gave the operator the right to read two Secrets there.
		given := verb == "get" && resource == "secrets" && namespace == "team" && (name == "work" || name == "words")
		if allowed(everywhere) || namespace == system && allowed(inSystem) || given {
			return nil
		}
		return apierrors.NewForbidden(schema.GroupResource{Group: gvk.Group, Resource: resource}, name, fmt.Errorf("the chart gives no right to %s", verb))
	}
	kind := func(o runtime.Object) schema.GroupVersionKind {
		gvk, err := c.raw.GroupVersionKindFor(o)
		if err != nil {
			t.Fatal(err)
		}
		return gvk
	}
	held := interceptor.NewClient(c.raw, interceptor.Funcs{
		Get: func(ctx context.Context, w client.WithWatch, key client.ObjectKey, o client.Object, opts ...client.GetOption) error {
			if err := may("get", kind(o), "", key.Namespace, key.Name); err != nil {
				return err
			}
			return w.Get(ctx, key, o, opts...)
		},
		List: func(ctx context.Context, w client.WithWatch, l client.ObjectList, opts ...client.ListOption) error {
			o := &client.ListOptions{}
			o.ApplyOptions(opts)
			if err := may("list", kind(l), "", o.Namespace, ""); err != nil {
				return err
			}
			return w.List(ctx, l, opts...)
		},
		Create: func(ctx context.Context, w client.WithWatch, o client.Object, opts ...client.CreateOption) error {
			if err := may("create", kind(o), "", o.GetNamespace(), o.GetName()); err != nil {
				return err
			}
			o.SetCreationTimestamp(metav1.Time{Time: c.now})
			return w.Create(ctx, o, opts...)
		},
		Delete: func(ctx context.Context, w client.WithWatch, o client.Object, opts ...client.DeleteOption) error {
			if err := may("delete", kind(o), "", o.GetNamespace(), o.GetName()); err != nil {
				return err
			}
			return w.Delete(ctx, o, opts...)
		},
		Update: func(_ context.Context, _ client.WithWatch, o client.Object, _ ...client.UpdateOption) error {
			return may("update", kind(o), "", o.GetNamespace(), o.GetName())
		},
		Patch: func(ctx context.Context, w client.WithWatch, o client.Object, p client.Patch, opts ...client.PatchOption) error {
			if err := may("patch", kind(o), "", o.GetNamespace(), o.GetName()); err != nil {
				return err
			}
			return w.Patch(ctx, o, p, opts...)
		},
		SubResourcePatch: func(ctx context.Context, w client.Client, sub string, o client.Object, p client.Patch, opts ...client.SubResourcePatchOption) error {
			if err := may("patch", kind(o), sub, o.GetNamespace(), o.GetName()); err != nil {
				return err
			}
			return w.SubResource(sub).Patch(ctx, o, p, opts...)
		},
		Apply: func(ctx context.Context, w client.WithWatch, a runtime.ApplyConfiguration, opts ...client.ApplyOption) error {
			o, ok := a.(interface {
				GetName() string
				GetNamespace() string
				GroupVersionKind() schema.GroupVersionKind
			})
			if !ok {
				t.Fatalf("unknown form %T", a)
			}
			for _, verb := range []string{"create", "patch"} {
				if err := may(verb, o.GroupVersionKind(), "", o.GetNamespace(), o.GetName()); err != nil {
					return err
				}
			}
			if o.GroupVersionKind().Kind == "NetworkPolicy" {
				return replace(ctx, w, a)
			}
			if err := w.Apply(ctx, a, opts...); err != nil || o.GroupVersionKind().Kind != "Service" {
				return err
			}
			// An API server gives the service an address.
			s := &corev1.Service{}
			if err := w.Get(ctx, client.ObjectKey{Namespace: o.GetNamespace(), Name: o.GetName()}, s); err != nil || s.Spec.ClusterIP != "" {
				return err
			}
			s.Spec.ClusterIP = "10.43.0.77"
			return w.Update(ctx, s)
		},
	})
	c.r = &Runs{
		Version: func(context.Context) (string, error) { return "v1.33.0", nil },
		Client:  held, Live: held, Now: func() time.Time { return c.now },
		Holds: func(context.Context) (time.Time, error) { return time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC), nil },
		Confirm: func(_ context.Context, asked []netcheck.Target) (out []netcheck.Confirmed) {
			for _, a := range asked {
				if !slices.Contains(c.silent, a.Name) {
					out = append(out, netcheck.Confirmed{Target: a, ConfirmedAt: c.now})
				}
			}
			return out
		},
		Config: Config{APITarget: "10.43.0.1:443", System: system, KeeperImage: keeperI, MaxRuns: 2, Ranges: []netip.Prefix{netip.MustParsePrefix("10.43.0.0/16")},
			APIServer: []netip.Prefix{netip.MustParsePrefix("192.0.2.10/32"), netip.MustParsePrefix("10.43.0.1/32")}},
	}
	return c
}

// replace stands in for an apply of a NetworkPolicy. The fake client adds a member `status` to it, which
// this kind does not have, and then refuses its own object.
func replace(ctx context.Context, w client.Client, a runtime.ApplyConfiguration) error {
	data, err := json.Marshal(a)
	if err != nil {
		return err
	}
	want, now := &networkingv1.NetworkPolicy{}, &networkingv1.NetworkPolicy{}
	if err := json.Unmarshal(data, want); err != nil {
		return err
	}
	err = w.Get(ctx, client.ObjectKeyFromObject(want), now)
	if apierrors.IsNotFound(err) {
		return w.Create(ctx, want)
	}
	if err != nil {
		return err
	}
	now.Spec = want.Spec
	return w.Update(ctx, now)
}

func usualPolicy() *v1alpha1.ClusterPolicy {
	return &v1alpha1.ClusterPolicy{
		ObjectMeta: metav1.ObjectMeta{Name: v1alpha1.ClusterPolicyName},
		Spec: v1alpha1.ClusterPolicySpec{
			Levels:  []v1alpha1.OfferedLevel{{Name: v1alpha1.LevelVM, RuntimeClass: "kata"}, {Name: v1alpha1.LevelContainer}},
			Images:  []v1alpha1.ImageOffer{{Name: "base", Reference: agentI, For: []v1alpha1.ProgramName{"command"}, Architectures: []v1alpha1.Architecture{"amd64"}}},
			Readers: []v1alpha1.Reader{"auditor"}, OutsideTarget: "198.51.100.7:443",
			// The administrator's word, which the tests with a Secret need. Without it each of them is refused.
			Secrets: v1alpha1.SecretsAllow,
		},
		// What the check found about the one node of the tests.
		Status: v1alpha1.ClusterPolicyStatus{Nodes: []v1alpha1.NodeReport{{
			Node: "n1", RuntimeClass: "kata", Time: metav1.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC), Ready: true,
			Kernel: "6.18.0-guest", NodeKernel: "6.1.0", BootID: "boot-n1", Architecture: "amd64",
		}}},
	}
}

func usualRun(change ...func(*v1alpha1.Run)) *v1alpha1.Run {
	run := &v1alpha1.Run{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "r", UID: uid, CreationTimestamp: metav1.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)},
		Spec: v1alpha1.RunSpec{
			CreatedBy: "ann", Interaction: "none", Life: "task",
			Program: v1alpha1.Program{Kind: "command", Argv: []v1alpha1.Argument{"secret-looking-argument"}},
		},
	}
	for _, f := range change {
		f(run)
	}
	return run
}

// coreKeysOf is what a core writes (go/core/cluster, keysText).
func coreKeysOf(mldsa, ecdsa string) *corev1.ConfigMap {
	return config(system, "core-keys", map[string]string{
		"keys.json": `[{"alg":"ML-DSA-87","key_id":"` + mldsa + `"},{"alg":"ECDSA-P384-SHA384","key_id":"` + ecdsa + `"}]`, "mark.json": "{}",
	})
}

func usual(t *testing.T, change ...func(*v1alpha1.Run)) *cluster {
	return newCluster(t, usualPolicy(), usualRun(change...), coreKeysOf(someDigest, someDigest),
		&nodev1.RuntimeClass{ObjectMeta: metav1.ObjectMeta{Name: "kata"}, Handler: "kata"},
		&corev1.Node{
			ObjectMeta: metav1.ObjectMeta{Name: "n1"}, Spec: corev1.NodeSpec{PodCIDR: "10.42.1.0/24", PodCIDRs: []string{"10.42.1.0/24"}},
			Status: corev1.NodeStatus{NodeInfo: corev1.NodeSystemInfo{KernelVersion: "6.1.0", BootID: "boot-n1", Architecture: "amd64"},
				Allocatable: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("8"), corev1.ResourceMemory: resource.MustParse("16Gi")},
				Conditions:  []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}}, Addresses: []corev1.NodeAddress{{Type: corev1.NodeInternalIP, Address: "192.0.2.7"}, {Type: corev1.NodeHostName, Address: "n1"}}},
		},
		&discoveryv1.EndpointSlice{ObjectMeta: metav1.ObjectMeta{Namespace: "default", Name: "kubernetes"},
			Endpoints: []discoveryv1.Endpoint{{Addresses: []string{"192.0.2.10"}}}, Ports: []discoveryv1.EndpointPort{{Port: to(int32(6443))}}},
		&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "core-0", Labels: map[string]string{PartLabel: PartCore}},
			Status: corev1.PodStatus{Phase: corev1.PodRunning, PodIP: "10.42.0.9"}})
}

// step runs the loop once.
func (c *cluster) step() ctrl.Result {
	c.t.Helper()
	out, err := c.r.Reconcile(ctx, ctrl.Request{NamespacedName: refName})
	if err != nil {
		c.t.Fatal(err)
	}
	return out
}

func (c *cluster) steps(n int) {
	c.t.Helper()
	for range n {
		c.step()
	}
}

func (c *cluster) run() *v1alpha1.Run {
	c.t.Helper()
	out := &v1alpha1.Run{}
	if err := c.raw.Get(ctx, refName, out); err != nil {
		c.t.Fatal(err)
	}
	return out
}

func (c *cluster) wantState(want v1alpha1.RunState) *v1alpha1.Run {
	c.t.Helper()
	run := c.run()
	if run.Status.State != want {
		c.t.Fatalf("the run is %q and not %q: %+v", run.Status.State, want, run.Status)
	}
	return run
}

// there gives an object, or nil.
func there[T any, P interface {
	*T
	client.Object
}](c *cluster, namespace, name string) P {
	c.t.Helper()
	o := P(new(T))
	err := c.raw.Get(ctx, client.ObjectKey{Namespace: namespace, Name: name}, o)
	if apierrors.IsNotFound(err) {
		return nil
	}
	if err != nil {
		c.t.Fatal(err)
	}
	return o
}

// kubelet writes what a node says about a container.
func (c *cluster) kubelet(name, container string, phase corev1.PodPhase, s corev1.ContainerStatus) {
	c.t.Helper()
	pod := there[corev1.Pod](c, runNS, name)
	if pod == nil {
		c.t.Fatalf("there is no pod %s", name)
	}
	s.Name = container
	pod.Status = corev1.PodStatus{Phase: phase, PodIP: "10.42.1.17", ContainerStatuses: []corev1.ContainerStatus{s}}
	if err := c.raw.Status().Update(ctx, pod); err != nil {
		c.t.Fatal(err)
	}
}

// running is a container whose two probes said yes.
func running() corev1.ContainerStatus { return answers(true, true) }

func answers(started, ready bool) corev1.ContainerStatus {
	return corev1.ContainerStatus{State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{}}, Started: &started, Ready: ready}
}

func ended(code int32, message string, at time.Time) corev1.ContainerStatus {
	return corev1.ContainerStatus{State: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{
		ExitCode: code, Message: message, FinishedAt: metav1.Time{Time: at},
	}}}
}

// running brings a run to where its program runs.
func (c *cluster) running() {
	c.t.Helper()
	c.steps(4)
	c.wantState(v1alpha1.StatePreparing)
	c.kubelet("keeper", "keeper", corev1.PodRunning, running())
	c.kubelet("agent", "agent", corev1.PodRunning, running())
	c.step()
	c.wantState(v1alpha1.StateRunning)
	c.step()
	c.wantState(v1alpha1.StateRunning)
}

// told is run.json as the keeper gets it, with the Secret that holds it.
func (c *cluster) told() (out runFile, own *corev1.Secret) {
	c.t.Helper()
	for _, v := range there[corev1.Pod](c, runNS, "keeper").Spec.Volumes {
		if v.Name == "run" {
			own = there[corev1.Secret](c, runNS, v.Secret.SecretName)
		}
	}
	// The keeper sees two folders. Their files have different names, so a test gets them together.
	for _, v := range there[corev1.Pod](c, runNS, "keeper").Spec.Volumes {
		if v.Name == "link" {
			maps.Copy(own.Data, there[corev1.Secret](c, runNS, v.Secret.SecretName).Data)
		}
	}
	if err := json.Unmarshal(own.Data["run.json"], &out); err != nil {
		c.t.Fatal(err)
	}
	return out, own
}

// The ends that a keeper tells.
const exited = `{"state":"completed","end":{"reason":"exited","exit_status":0},"log":"whole"}`

// checked says that the check looked at the nodes just now, for a test that moves the clock.
func (c *cluster) checked() {
	c.t.Helper()
	p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
	for i := range p.Status.Nodes {
		p.Status.Nodes[i].Time = metav1.Time{Time: c.now}
	}
	if err := c.raw.Status().Update(ctx, p); err != nil {
		c.t.Fatal(err)
	}
}
