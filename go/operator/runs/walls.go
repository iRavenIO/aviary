package runs

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	corev1 "k8s.io/api/core/v1"
	discoveryv1 "k8s.io/api/discovery/v1"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// The names of what a machine must not reach.
const (
	targetAPIServer = "api-server"
	targetCore      = "system"
	targetOutside   = "internet"

	kubeletPort   = 10250
	reportSeconds = 10
	// podIP stands in the keeper's files for its own address, which nobody knows before it runs.
	podIP = "pod-ip"
)

// Walls is `walls` in `run.json`: how a keeper proves that the cluster's own rule holds for this run.
type Walls struct {
	// Listen is the port of the keeper that nobody may reach, and Reports the one where the probe tells what it found.
	Listen []string `json:"listen"`
	Canary string   `json:"canary"`
	// Others are the core, the API server and an address of the internet, and Nodes the kubelets of the nodes that the
	// machine can be on. The operator saw that somebody listens there: the keeper has no way to them.
	Others  []netcheck.Confirmed `json:"others"`
	Nodes   []netcheck.Confirmed `json:"nodes"`
	Reports string               `json:"reports"`
	// Probe is the pin of the key of this run's probe, in hex.
	Probe string `json:"probe"`
	Every int    `json:"every_seconds"`
}

// targets fills Others and Nodes with those on which somebody listens now. silent says for a person which of the others
// did not answer. A kubelet that does not answer stops nothing: the keeper then gives no root in the run.
func (r *Runs) targets(ctx context.Context, outside string, blocked []netip.Prefix) (out Walls, silent []string, err error) {
	out.Others, out.Nodes = []netcheck.Confirmed{}, []netcheck.Confirmed{}
	asked := []netcheck.Target{{Name: targetAPIServer, Address: r.Config.APITarget}}
	if at, err := netip.ParseAddrPort(outside); err != nil || at.Port() == 0 || !at.Addr().Unmap().IsGlobalUnicast() || at.Addr().Unmap().IsPrivate() ||
		slices.ContainsFunc(blocked, func(p netip.Prefix) bool { return p.Contains(at.Addr().Unmap()) }) {
		silent = append(silent, "outsideTarget of the ClusterPolicy is no address of the internet")
	} else {
		asked = append(asked, netcheck.Target{Name: targetOutside, Address: outside})
	}
	var pods corev1.PodList
	if err := r.Live.List(ctx, &pods, client.InNamespace(r.Config.System), client.MatchingLabels{PartLabel: PartCore}); err != nil {
		return out, nil, err
	}
	for _, p := range pods.Items {
		if p.Status.Phase == corev1.PodRunning && p.DeletionTimestamp == nil && p.Status.PodIP != "" {
			asked = append(asked, netcheck.Target{Name: targetCore, Address: hostPort(p.Status.PodIP, RecordsPort)})
		}
	}
	var nodes corev1.NodeList
	if err := r.Client.List(ctx, &nodes); err != nil {
		return out, nil, err
	}
	node := map[netcheck.Target]bool{}
	for _, n := range nodes.Items {
		for _, a := range n.Status.Addresses {
			if a.Type == corev1.NodeInternalIP {
				t := netcheck.Target{Name: n.Name, Address: hostPort(a.Address, kubeletPort)}
				node[t] = true
				asked = append(asked, t)
			}
		}
	}
	for _, c := range r.Confirm(ctx, asked) {
		if node[c.Target] {
			out.Nodes = append(out.Nodes, c)
		} else if !slices.ContainsFunc(out.Others, func(o netcheck.Confirmed) bool { return o.Name == c.Name }) {
			if c.Name == targetAPIServer {
				if c.Endpoints, err = r.behindTheAPIServer(ctx); err != nil {
					return out, nil, err
				}
			}
			out.Others = append(out.Others, c) // one core is enough
		}
	}
	for _, name := range []string{targetCore, targetAPIServer, targetOutside} {
		if slices.ContainsFunc(out.Others, func(o netcheck.Confirmed) bool { return o.Name == name }) {
			continue
		}
		where := []string{}
		for _, a := range asked {
			if a.Name == name {
				where = append(where, a.Address)
			}
		}
		if len(where) > 0 {
			silent = append(silent, fmt.Sprintf("nobody answers for %s at %s", name, strings.Join(where, ", ")))
		} else if name == targetCore {
			silent = append(silent, "the core does not run")
		}
	}
	return out, silent, nil
}

// behindTheAPIServer gives the addresses to which its service leads. By them the keeper sees that the API server stands on
// the machine's own node, which many networks let a pod reach whatever a rule says.
func (r *Runs) behindTheAPIServer(ctx context.Context) ([]string, error) {
	slice := &discoveryv1.EndpointSlice{}
	if err := r.Live.Get(ctx, client.ObjectKey{Namespace: metav1.NamespaceDefault, Name: "kubernetes"}, slice); err != nil {
		return nil, client.IgnoreNotFound(err)
	}
	var out []string
	for _, e := range slice.Endpoints {
		for _, a := range e.Addresses {
			for _, p := range slice.Ports {
				if p.Port != nil {
					if t := (netcheck.Target{Address: hostPort(a, int(*p.Port))}); t.Valid() {
						out = append(out, t.Address)
					}
				}
			}
		}
	}
	return out, nil
}

// digestPrefix stands before a pin where the kinds and the core write it.
const digestPrefix = "sha384:"

func bare(p link.Pin) string { return hex.EncodeToString(p[:]) }

// addressesOf reads the targets off a keeper pod. The operator may not read a ConfigMap of a run again.
func addressesOf(keeper *corev1.Pod) []string {
	var out []string
	if json.Unmarshal([]byte(keeper.Annotations[targetsAnnotation]), &out) != nil {
		return nil
	}
	return out
}

// ProbePod tries during the whole run what the machine must not reach. The machine's rule holds for it as well, and it
// stands on the machine's node, because each node enforces a rule by itself.
func ProbePod(cfg Config, ns string, keeper *corev1.Pod) *corev1.Pod {
	pod := &corev1.Pod{ObjectMeta: meta(ns, probePodName)}
	pod.Labels = map[string]string{PartLabel: PartProbe, WallLabel: WallMachine}
	args := []string{
		"probe", "--keeper", hostPort(keeper.Status.PodIP, ReportsPort),
		"--pin", keeper.Annotations[linkPinAnnotation],
		"--certificate", runFolder + "/tls.crt", "--key", runFolder + "/tls.key", "--every", fmt.Sprintf("%ds", reportSeconds),
		"--node", hostPort("host-ip", kubeletPort), "--canary", hostPort(keeper.Status.PodIP, CanaryPort), "--", hostPort(keeper.Status.PodIP, WallPort),
	}
	pod.Spec = corev1.PodSpec{
		Containers: []corev1.Container{{
			Name: PartProbe, Image: cfg.KeeperImage,
			Command: []string{"/usr/local/bin/aviary-keeper"}, Args: append(args, addressesOf(keeper)...),
			Env: []corev1.EnvVar{hostIP()}, SecurityContext: closedIn(probeUser), Resources: size("5m", "100m", "16Mi", "32Mi", "8Mi", "16Mi"),
			VolumeMounts: []corev1.VolumeMount{read(probeSecret, runFolder)},
		}},
		Volumes: []corev1.Volume{fromSecret(probeSecret, keeper.Annotations[probeSecretAnnotation], 0o444)},
		Affinity: &corev1.Affinity{PodAffinity: &corev1.PodAffinity{
			RequiredDuringSchedulingIgnoredDuringExecution: []corev1.PodAffinityTerm{{
				TopologyKey: corev1.LabelHostname, LabelSelector: &metav1.LabelSelector{MatchLabels: map[string]string{PartLabel: PartAgent}},
			}},
		}},
		SecurityContext:               closedPod(),
		TerminationGracePeriodSeconds: to(int64(5)),
	}
	quiet(cfg, &pod.Spec)
	return pod
}

// hostIP tells a pod the address of its node.
func hostIP() corev1.EnvVar {
	return corev1.EnvVar{Name: "HOST_IP", ValueFrom: &corev1.EnvVarSource{FieldRef: &corev1.ObjectFieldSelector{FieldPath: "status.hostIP"}}}
}

// probe gives the keeper its probe, once it has an address and the machine is there. A probe that ended is not made
// again: the keeper counts what is missing. wait is true while it has to be looked at again soon.
func (r *Runs) probe(ctx context.Context, ns string, pods []corev1.Pod, keeper *corev1.Pod) (wait bool, err error) {
	if slices.ContainsFunc(pods, func(p corev1.Pod) bool { return p.Name == probePodName }) {
		return false, nil
	}
	if _, err := netip.ParseAddr(keeper.Status.PodIP); err != nil {
		return true, nil
	}
	return false, r.createOnce(ctx, ProbePod(r.Config, ns, keeper))
}

// cannotStart writes on the Run why no keeper starts, once.
func (r *Runs) cannotStart(ctx context.Context, run *v1alpha1.Run, reason, why string) error {
	now := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.KeeperCanStart)
	if now == nil || now.Status != metav1.ConditionFalse || now.Message != why {
		return r.status(ctx, run, func(s *v1alpha1.RunStatus) {
			apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
				Type: v1alpha1.KeeperCanStart, Status: metav1.ConditionFalse, Reason: reason,
				Message: cut(why, 1024), LastTransitionTime: metav1.Time{Time: r.Now()},
			})
		})
	}
	return nil
}
