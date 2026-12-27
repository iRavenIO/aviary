package runs

import (
	"context"
	"crypto/sha512"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/link"
	corev1 "k8s.io/api/core/v1"
	nodev1 "k8s.io/api/node/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// The check of the nodes for the level vm. It changes nothing on a node: it reads what the API says of each node and
// starts on it one short pod of the RuntimeClass, without any right, which tells the kernel that it sees.
const (
	checkEvery  = time.Hour     // a node is looked at again after this
	reportLimit = 3 * time.Hour // no run starts on a report that is older
	checkLimit  = 2 * time.Minute
	checksAtOne = 2
	mostNodes   = 64
	// notMade begins the reason of a node whose probe pod the cluster did not take. It is tried again at each look.
	notMade = "The probe pod could not be made"
	// kataHandler begins the handler of every RuntimeClass of Kata Containers. A class with another handler gives no vm.
	kataHandler = "kata"
	bootNote    = v1alpha1.Group + "/boot-id"
)

// vmClass gives the RuntimeClass of the level vm, or nothing when the policy offers none.
func vmClass(spec v1alpha1.ClusterPolicySpec) string {
	for _, l := range spec.Levels {
		if l.Name == v1alpha1.LevelVM {
			return l.RuntimeClass
		}
	}
	return ""
}

// checkNodes gives the report on each node, and says whether a probe is still on its way.
func (r *Runs) checkNodes(ctx context.Context, policy *v1alpha1.ClusterPolicy) (out []v1alpha1.NodeReport, busy bool, err error) {
	name := vmClass(policy.Spec)
	if r.Config.CheckNamespace == "" {
		return nil, false, nil // the chart made no place for the probes: no node passes
	}
	var pods corev1.PodList
	if err := r.Live.List(ctx, &pods, client.InNamespace(r.Config.CheckNamespace)); err != nil {
		return nil, false, err
	}
	var class *nodev1.RuntimeClass
	if name != "" {
		c := &nodev1.RuntimeClass{}
		if err := r.Live.Get(ctx, client.ObjectKey{Name: name}, c); err == nil {
			class = c
		} else if client.IgnoreNotFound(err) != nil {
			return nil, false, err
		}
	}
	var nodes corev1.NodeList
	if class != nil {
		if err := r.Client.List(ctx, &nodes); err != nil {
			return nil, false, err
		}
	}
	slices.SortFunc(nodes.Items, func(a, b corev1.Node) int { return strings.Compare(a.Name, b.Name) })
	wanted := map[string]bool{}
	running := len(pods.Items)
	for i := range nodes.Items[:min(len(nodes.Items), mostNodes)] {
		node := &nodes.Items[i]
		info := node.Status.NodeInfo
		old := reportOn(policy.Status.Nodes, node.Name)
		same := old != nil && old.RuntimeClass == name && old.BootID == info.BootID && old.NodeKernel == info.KernelVersion
		now := func(ready bool, kernel, form string, args ...any) v1alpha1.NodeReport {
			return v1alpha1.NodeReport{Node: node.Name, RuntimeClass: name, Time: metav1.Time{Time: r.Now()}, Ready: ready, Kernel: kernel,
				NodeKernel: info.KernelVersion, BootID: info.BootID, Architecture: info.Architecture, Reason: cut(fmt.Sprintf(form, args...), 512)}
		}
		if why := unfitNode(node, class); why != "" {
			// Without a boot id: what was seen without a pod is never taken for a look at the node.
			x := now(false, "", "%s", why)
			x.BootID = ""
			if old != nil && !old.Ready && old.BootID == "" && old.Reason == x.Reason {
				x = *old
			}
			out = append(out, x)
			continue
		}
		if same && r.Now().Sub(old.Time.Time) < checkEvery && !strings.HasPrefix(old.Reason, notMade) {
			out = append(out, *old)
			continue
		}
		pod := r.probePod(node.Name, name, info.BootID)
		wanted[pod.Name] = true
		at := slices.IndexFunc(pods.Items, func(p corev1.Pod) bool { return p.Name == pod.Name })
		if at < 0 {
			if running < checksAtOne {
				if err := r.createOnce(ctx, pod); err != nil {
					x := now(false, "", "%s: %v", notMade, err)
					if same && old.Ready && r.Now().Sub(old.Time.Time) < reportLimit {
						// A passing fault of the API takes nothing from a node that passed. The time stays, so it still
						// ends at reportLimit.
						reason := x.Reason
						x = *old
						x.Reason = reason
					}
					out = append(out, x)
					continue
				}
				running++
			}
			if same {
				out = append(out, *old) // it holds until the next look is over, and never past reportLimit
			}
			busy = true
			continue
		}
		seen := &pods.Items[at]
		var report *v1alpha1.NodeReport
		switch done := terminated(seen); {
		case seen.Annotations[bootNote] != info.BootID:
			// The node came up again since. Another pod looks.
		case changed(pod, seen) != "":
			x := now(false, "", "The node is not checked: %s.", changed(pod, seen))
			report = &x
		case done != nil && done.ExitCode == 0:
			var said struct {
				Kernel string `json:"kernel"`
				BootID string `json:"boot_id"`
			}
			x := now(false, "", "The probe pod did not say what kernel it sees.")
			if json.Unmarshal([]byte(done.Message), &said) == nil && said.Kernel != "" && said.BootID != "" {
				why := link.SharesKernel(said.Kernel, said.BootID, info.KernelVersion, info.BootID)
				if slices.ContainsFunc(nodes.Items, func(n corev1.Node) bool { return link.SameBoot(n.Status.NodeInfo.BootID, said.BootID) }) {
					why = "it runs on the kernel of a node, so it is no virtual machine"
				}
				if why != "" {
					x = now(false, said.Kernel, "The pod of the RuntimeClass %q is not apart from its node: %s.", name, why)
				} else {
					x = now(true, said.Kernel, "A pod of the RuntimeClass %q sees the kernel %s, the node has %s.", name, said.Kernel, info.KernelVersion)
				}
			}
			report = &x
		case done != nil || over(seen) || r.Now().Sub(seen.CreationTimestamp.Time) > checkLimit:
			x := now(false, "", "A pod of the RuntimeClass %q did not run on this node: %s", name, whyNotRun(seen))
			report = &x
		}
		if report == nil {
			busy = true
			if same {
				out = append(out, *old)
			}
			if seen.Annotations[bootNote] == info.BootID {
				continue
			}
		} else {
			out = append(out, *report)
		}
		if err := client.IgnoreNotFound(r.Client.Delete(ctx, seen)); err != nil {
			return nil, false, err
		}
	}
	for i := range pods.Items { // of a node that is gone, or of another class
		if p := &pods.Items[i]; !wanted[p.Name] {
			if err := client.IgnoreNotFound(r.Client.Delete(ctx, p)); err != nil {
				return nil, false, err
			}
		}
	}
	return out, busy, nil
}

func reportOn(all []v1alpha1.NodeReport, node string) *v1alpha1.NodeReport {
	if i := slices.IndexFunc(all, func(n v1alpha1.NodeReport) bool { return n.Node == node }); i >= 0 {
		return &all[i]
	}
	return nil
}

// unfitNode says what can be seen of a node, without a pod, that keeps the level vm from it.
func unfitNode(node *corev1.Node, class *nodev1.RuntimeClass) string {
	if !strings.HasPrefix(class.Handler, kataHandler) {
		return fmt.Sprintf("The handler %q of the RuntimeClass %q is not one of Kata Containers.", class.Handler, class.Name)
	}
	if s := class.Scheduling; s != nil && !labels.SelectorFromSet(s.NodeSelector).Matches(labels.Set(node.Labels)) {
		return fmt.Sprintf("The node does not have the labels that the RuntimeClass %q asks for.", class.Name)
	}
	ready := slices.ContainsFunc(node.Status.Conditions, func(c corev1.NodeCondition) bool {
		return c.Type == corev1.NodeReady && c.Status == corev1.ConditionTrue
	})
	if !ready || node.Spec.Unschedulable {
		return "The node is not ready, or takes no new pods."
	}
	if node.Status.NodeInfo.BootID == "" || node.Status.NodeInfo.KernelVersion == "" {
		return "The node does not say which kernel it runs."
	}
	return ""
}

// changed says what of the probe pod is not as the operator made it, or nothing. What such a pod says is not believed.
func changed(want, seen *corev1.Pod) string {
	class := func(p *corev1.Pod) string {
		if p.Spec.RuntimeClassName == nil {
			return ""
		}
		return *p.Spec.RuntimeClassName
	}
	c := seen.Spec.Containers
	switch {
	case class(seen) != class(want):
		return "the probe pod has another RuntimeClass"
	case !equality.Semantic.DeepEqual(seen.Spec.Affinity, want.Spec.Affinity) ||
		seen.Spec.NodeName != "" && seen.Spec.NodeName != want.Spec.Affinity.NodeAffinity.RequiredDuringSchedulingIgnoredDuringExecution.NodeSelectorTerms[0].MatchFields[0].Values[0]:
		return "the probe pod is not held to its node"
	case len(c) != 1 || len(seen.Spec.InitContainers) != 0 || c[0].Image != want.Spec.Containers[0].Image ||
		!slices.Equal(c[0].Command, want.Spec.Containers[0].Command) || !slices.Equal(c[0].Args, want.Spec.Containers[0].Args):
		return "the probe pod runs another image or program"
	case len(seen.OwnerReferences) != 0:
		return "the probe pod has an owner"
	}
	return ""
}

func terminated(p *corev1.Pod) *corev1.ContainerStateTerminated {
	for _, c := range p.Status.ContainerStatuses {
		return c.State.Terminated
	}
	return nil
}

func whyNotRun(p *corev1.Pod) string {
	for _, c := range p.Status.ContainerStatuses {
		if w := c.State.Waiting; w != nil && w.Reason != "" {
			return w.Reason
		}
		if t := c.State.Terminated; t != nil {
			return fmt.Sprintf("it ended with %d (%s).", t.ExitCode, t.Reason)
		}
	}
	for _, c := range p.Status.Conditions {
		if c.Status == corev1.ConditionFalse && c.Message != "" {
			return c.Message
		}
	}
	return "it was not ready within two minutes."
}

// probePod is the pod that looks at one node: nothing of the node, no token, no root, and a short life.
func (r *Runs) probePod(node, class, bootID string) *corev1.Pod {
	sum := sha512.Sum384([]byte(node + "\x00" + class))
	name := fmt.Sprintf("check-%x", sum[:8])
	small := corev1.ResourceList{
		corev1.ResourceCPU: resource.MustParse("10m"), corev1.ResourceMemory: resource.MustParse("32Mi"),
		corev1.ResourceEphemeralStorage: resource.MustParse("16Mi"),
	}
	pod := &corev1.Pod{ObjectMeta: meta(r.Config.CheckNamespace, name)}
	pod.Annotations = map[string]string{bootNote: bootID}
	pod.Spec = corev1.PodSpec{
		RuntimeClassName: to(class),
		Affinity:         onlyOn([]string{node}),
		Containers: []corev1.Container{{
			Name: "check", Image: r.Config.KeeperImage, Command: []string{"/usr/local/bin/aviary-keeper"},
			Args:      []string{"kernel", "--message", corev1.TerminationMessagePathDefault},
			Resources: corev1.ResourceRequirements{Requests: small, Limits: small}, SecurityContext: closedIn(probeUser),
		}},
		SecurityContext: closedPod(),
	}
	quiet(r.Config, &pod.Spec)
	pod.Spec.ActiveDeadlineSeconds = to(int64(checkLimit / time.Second))
	return pod
}

// onlyOn lets a pod stand on one of these nodes and no other. A term takes one name, and any term is enough.
func onlyOn(names []string) *corev1.Affinity {
	terms := []corev1.NodeSelectorTerm{}
	for _, n := range names {
		terms = append(terms, corev1.NodeSelectorTerm{MatchFields: []corev1.NodeSelectorRequirement{
			{Key: metav1.ObjectNameField, Operator: corev1.NodeSelectorOpIn, Values: []string{n}},
		}})
	}
	return &corev1.Affinity{NodeAffinity: &corev1.NodeAffinity{
		RequiredDuringSchedulingIgnoredDuringExecution: &corev1.NodeSelector{NodeSelectorTerms: terms},
	}}
}

// passed gives the nodes on which a run of the level vm with this image can stand now, or the reason why there is
// none. A report that is old, or of a node that changed since, counts for nothing.
func (r *Runs) passed(ctx context.Context, policy *v1alpha1.ClusterPolicy, class string, image v1alpha1.ImageOffer) ([]string, error) {
	no := func(form string, args ...any) ([]string, error) { return nil, refuse("not_offered", form, args...) }
	rc := &nodev1.RuntimeClass{}
	if class == "" {
		return no("The level \"vm\" needs a RuntimeClass, and none is named.")
	}
	if err := r.Live.Get(ctx, client.ObjectKey{Name: class}, rc); err != nil {
		if client.IgnoreNotFound(err) != nil {
			return nil, err
		}
		return no("The level \"vm\" needs the RuntimeClass %q, which this cluster does not have.", class)
	}
	if len(image.Architectures) == 0 {
		return no("The image %q names no architectures in the ClusterPolicy, so it cannot run at the level \"vm\".", image.Name)
	}
	var nodes corev1.NodeList
	if err := r.Client.List(ctx, &nodes); err != nil {
		return nil, err
	}
	need := r.needed(policy.Spec.Machine, rc)
	var out []string
	old := false // a node that passed, whose report alone is too old: the next look renews it
	why := "No node was checked yet; the check runs once the ClusterPolicy offers the level."
	for i := range nodes.Items {
		node := &nodes.Items[i]
		p := reportOn(policy.Status.Nodes, node.Name)
		switch info := node.Status.NodeInfo; {
		case p == nil || p.RuntimeClass != class:
		case !p.Ready:
			why = p.Reason
		case r.Now().Sub(p.Time.Time) > reportLimit:
			why = "The last check of the node is too old."
			old = old || p.BootID == info.BootID && unfitNode(node, rc) == ""
		case p.BootID != info.BootID || p.NodeKernel != info.KernelVersion || unfitNode(node, rc) != "":
			why = "The node changed since it was checked."
		case !slices.Contains(image.Architectures, v1alpha1.Architecture(info.Architecture)):
			why = fmt.Sprintf("The image %q has no %s, which the node has.", image.Name, info.Architecture)
		case !holds(node.Status.Allocatable, need):
			why = "No node is large enough for the machine of a run and the overhead of its RuntimeClass."
		default:
			out = append(out, node.Name)
		}
	}
	if len(out) == 0 {
		if old && r.Config.CheckNamespace != "" {
			return nil, &waiting{"The nodes are being checked again for the level \"vm\"."}
		}
		return no("No node passed the check for the level \"vm\". %s", why)
	}
	slices.Sort(out)
	return out, nil
}

// waiting is for a run that cannot be decided yet and soon can.
type waiting struct{ message string }

func (w *waiting) Error() string { return w.message }

// needed is what the machine of a run takes of its node: its own size and what the RuntimeClass adds for the VM.
func (r *Runs) needed(size v1alpha1.MachineSize, rc *nodev1.RuntimeClass) corev1.ResourceList {
	out := corev1.ResourceList{
		corev1.ResourceCPU:    orElse(size.CPU, "2"),
		corev1.ResourceMemory: orElse(size.Memory, "4Gi"),
	}
	if rc.Overhead != nil {
		for name, q := range rc.Overhead.PodFixed {
			sum := out[name]
			sum.Add(q)
			out[name] = sum
		}
	}
	return out
}

func holds(has, need corev1.ResourceList) bool {
	for name, q := range need {
		if have := has[name]; have.Cmp(q) < 0 {
			return false
		}
	}
	return true
}

// stands gives the nodes for the machine of a run that was already prepared at the level vm, from what its status
// kept. The check is asked again: time passed since, and a node can have changed.
func (r *Runs) stands(ctx context.Context, policy *v1alpha1.ClusterPolicy, s v1alpha1.RunStatus) ([]string, error) {
	if s.Image == nil {
		return nil, refuse("not_offered", "It is not known which image the run has.")
	}
	return r.passed(ctx, policy, s.RuntimeClass, v1alpha1.ImageOffer{Name: s.Image.Name, Architectures: s.Image.Architectures})
}

// notAsMade says what of the machine of a run is not as the operator made it, or nothing. Admission in a cluster can
// change a pod, and a machine that lost its RuntimeClass or its nodes is no VM.
func notAsMade(pod *corev1.Pod, s v1alpha1.RunStatus) string {
	class := ""
	if pod.Spec.RuntimeClassName != nil {
		class = *pod.Spec.RuntimeClassName
	}
	if class != s.RuntimeClass {
		return fmt.Sprintf("The machine of the run has the RuntimeClass %q and not %q.", class, s.RuntimeClass)
	}
	if s.Level != v1alpha1.LevelVM {
		return ""
	}
	var names []string
	if a := pod.Spec.Affinity; a != nil && a.NodeAffinity != nil && a.NodeAffinity.RequiredDuringSchedulingIgnoredDuringExecution != nil {
		for _, t := range a.NodeAffinity.RequiredDuringSchedulingIgnoredDuringExecution.NodeSelectorTerms {
			if len(t.MatchFields) != 1 || t.MatchFields[0].Key != metav1.ObjectNameField || t.MatchFields[0].Operator != corev1.NodeSelectorOpIn {
				return "The machine of the run is no longer held to the nodes that passed."
			}
			names = append(names, t.MatchFields[0].Values...)
		}
	}
	if class == "" || len(names) == 0 || pod.Spec.NodeName != "" && !slices.Contains(names, pod.Spec.NodeName) {
		return "The machine of the run is no longer held to the nodes that passed."
	}
	return ""
}

// The members of run.json for a run at the level vm, as go/keeper reads them.
type isolation struct {
	RuntimeClass string       `json:"runtime_class"`
	Nodes        []nodeKernel `json:"nodes"`
}

type nodeKernel struct {
	Name      string   `json:"name"`
	Addresses []string `json:"addresses"`
	Kernel    string   `json:"kernel"`
	BootID    string   `json:"boot_id"`
	MayRun    bool     `json:"may_run"`
}

// isolationOf tells the keeper the kernel of every node, and on which of them the machine can stand.
func (r *Runs) isolationOf(ctx context.Context, class string, may []string) (*isolation, error) {
	var nodes corev1.NodeList
	if err := r.Client.List(ctx, &nodes); err != nil {
		return nil, err
	}
	out := &isolation{RuntimeClass: class}
	for _, n := range nodes.Items {
		k := nodeKernel{Name: n.Name, Addresses: []string{}, Kernel: n.Status.NodeInfo.KernelVersion, BootID: n.Status.NodeInfo.BootID, MayRun: slices.Contains(may, n.Name)}
		for _, a := range n.Status.Addresses {
			if a.Type == corev1.NodeInternalIP {
				k.Addresses = append(k.Addresses, a.Address)
			}
		}
		out.Nodes = append(out.Nodes, k)
	}
	return out, nil
}

// rootFor says why a run gets no root, or nothing. Only the level vm has it, and only where the ClusterPolicy allows
// it for every run: nobody can be asked during a run on a cluster yet, so `ask` is a no.
func rootFor(s v1alpha1.RunSpec, level v1alpha1.Level, mode v1alpha1.RootMode) string {
	switch {
	case textOf(s, keyUser) != "root":
		return "A run on a cluster has no sudo. To be root in its machine, set run.guest.user to \"root\"."
	case level != v1alpha1.LevelVM:
		return fmt.Sprintf("Root is given only at the level \"vm\", where the machine is a VM of its own; this run has %q.", level)
	case mode == v1alpha1.RootAllow:
		return ""
	case mode == v1alpha1.RootAsk:
		return "The ClusterPolicy wants a person to decide about root, and a run on a cluster cannot ask one yet, so it is denied."
	}
	return "The ClusterPolicy gives no root on this cluster."
}
