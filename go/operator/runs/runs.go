package runs

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/version"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"
)

var errNoAddress = errors.New("the service of the keeper has no address yet")

// Runs follows each Run from its creation to its removal.
type Runs struct {
	// Client reads the kinds, the namespaces and the nodes from a cache. Live asks the API server. What
	// decides whether something is made or removed is always asked there.
	Client client.Client
	Live   client.Reader
	Config Config
	// Holds says whether the rules of the cluster hold, and since when what others made can be trusted
	// (Guard.Check).
	Holds func(context.Context) (time.Time, error)
	// Version gives the version of the API server, such as v1.33.1.
	Version func(context.Context) (string, error)
	Now     func() time.Time
	// Confirm gives those of the targets on which somebody listens (netcheck.Confirm).
	Confirm func(context.Context, []netcheck.Target) []netcheck.Confirmed

	places sync.Mutex
}

// Reconcile brings one run one step further.
func (r *Runs) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	run := &v1alpha1.Run{}
	if err := r.Client.Get(ctx, req.NamespacedName, run); err != nil {
		// A Run that went without its finalizer leaves a namespace. Leftovers removes it.
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	ns := NamespaceOf(string(run.UID))
	if ns == "" {
		return ctrl.Result{}, errors.New("the API server gave a uid in an unknown form")
	}
	if !run.DeletionTimestamp.IsZero() {
		return r.removed(ctx, run, ns)
	}
	if run.Status.State.Ended() {
		return r.ended(ctx, run, ns)
	}
	if !controllerutil.ContainsFinalizer(run, finalizer) {
		before := run.DeepCopy()
		controllerutil.AddFinalizer(run, finalizer)
		if err := r.Client.Patch(ctx, run, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{})); err != nil {
			return ctrl.Result{}, err
		}
	}
	if run.Status.ID == "" {
		if err := r.trusted(ctx, run); err != nil {
			return r.stopped(ctx, run, err)
		}
		id, err := runID(run)
		if err != nil {
			return ctrl.Result{}, err
		}
		err = r.status(ctx, run, func(s *v1alpha1.RunStatus) {
			s.ID = id
			s.State = v1alpha1.StatePreparing
		})
		if err != nil {
			return ctrl.Result{}, err
		}
	}
	result, err := r.live(ctx, run, ns)
	if err != nil {
		return r.stopped(ctx, run, err)
	}
	return result, nil
}

// stopped ends a run that was refused, and lets one wait while a rule of the cluster does not hold.
func (r *Runs) stopped(ctx context.Context, run *v1alpha1.Run, err error) (ctrl.Result, error) {
	var wait *waiting
	if errors.As(err, &wait) {
		if r.Now().Sub(run.CreationTimestamp.Time) < preparingLimit {
			return ctrl.Result{RequeueAfter: lookAgain}, nil
		}
		err = refuse("not_offered", "%s It took too long.", wait.message)
	}
	var no *refusal
	if errors.As(err, &no) {
		return r.end(ctx, run, report{
			Reason: v1alpha1.EndNotStarted, Failure: &failure{Code: no.code, Message: cut(no.message, 1024)},
		})
	}
	var open *NotHeld
	if errors.As(err, &open) {
		log.FromContext(ctx).Error(err, "no run starts")
		return ctrl.Result{RequeueAfter: 30 * time.Second}, nil
	}
	return ctrl.Result{}, err
}

// trusted says whether the rule aviary-runs was there when the Run was created. Without it nobody checked
// who created the Run and whether he may read the Secrets it names.
func (r *Runs) trusted(ctx context.Context, run *v1alpha1.Run) error {
	from, err := r.since(ctx)
	if err == nil && run.CreationTimestamp.Time.Before(from) {
		return refuse("start_failed", "This Run is older than the rule aviary-runs of the cluster, so nobody checked who created it. Create it again.")
	}
	return err
}

// since gives the time from which on others made nothing unchecked. A time that nobody knows trusts nothing.
func (r *Runs) since(ctx context.Context) (time.Time, error) {
	from, err := r.Holds(ctx)
	if err == nil && from.IsZero() {
		err = &NotHeld{"nobody knows since when the rule aviary-runs has been there"}
	}
	return from, err
}

// live is a run that has not ended. A refusal is only given before its first keeper.
func (r *Runs) live(ctx context.Context, run *v1alpha1.Run, ns string) (ctrl.Result, error) {
	if run.Spec.Stop && slices.Contains([]v1alpha1.RunState{"", v1alpha1.StatePreparing, v1alpha1.StateWaiting}, run.Status.State) {
		return r.end(ctx, run, report{Reason: v1alpha1.EndStopped})
	}
	if result, late, err := r.late(ctx, run); late || err != nil {
		return result, err
	}
	first := run.Status.Keeper == nil
	if first {
		if err := r.trusted(ctx, run); err != nil {
			return ctrl.Result{}, err
		}
		if before := run.Spec.StartBefore; before != nil && before.After(run.CreationTimestamp.Add(mostStartBefore)) {
			return ctrl.Result{}, refuse("start_failed", "startBefore is at most 30 days after the creation.")
		}
	}
	var c *choice
	if run.Status.Image == nil {
		var err error
		if c, err = r.choose(ctx, run); err != nil {
			return ctrl.Result{}, err
		}
	}
	there, err := r.namespace(ctx, run, ns)
	if err != nil {
		return ctrl.Result{}, err
	}
	if !there {
		return r.end(ctx, run, report{Reason: v1alpha1.EndMachineLost, Failure: &failure{
			Code: "machine_lost", Message: "The namespace of the run is gone.",
		}})
	}
	if c != nil {
		if err := r.status(ctx, run, c.write); err != nil {
			return ctrl.Result{}, err
		}
	}
	pods, err := r.pods(ctx, ns)
	if err != nil {
		return ctrl.Result{}, err
	}
	keeper, agent := podOf(pods, keeperPodName), podOf(pods, agentPod)
	policy, err := r.policy(ctx)
	if err != nil {
		return ctrl.Result{}, err
	}
	if policy == nil {
		if first || agent == nil && run.Status.State == v1alpha1.StatePreparing {
			return ctrl.Result{}, errNoPolicy
		}
		policy = &v1alpha1.ClusterPolicy{} // it went while the run lives: no exception stays open
	}
	var given map[string][]byte
	if first && keeper == nil {
		if given, err = r.carried(ctx, run, policy); err != nil {
			return ctrl.Result{}, err
		}
	}
	// The rules come before the pods.
	address, err := r.followed(ctx, run, ns, policy.Spec.GuardExceptions)
	if errors.Is(err, errNoAddress) {
		return ctrl.Result{RequeueAfter: lookAgain}, nil
	}
	if err != nil {
		return ctrl.Result{}, err
	}

	if keeper == nil {
		if !first {
			return r.afterKeeper(ctx, run, ns, address, nil, agent, policy.Spec)
		}
		return r.startKeeper(ctx, run, ns, address, given, policy.Spec)
	}
	if err := r.record(ctx, run, keeper); err != nil {
		return ctrl.Result{}, err
	}
	// The keeper holds the address that the probe names against its own, and the probe is only asked to stand beside the
	// machine. The names of the two nodes are known here.
	if together(run.Status, keeper, agent) {
		return r.end(ctx, run, report{Reason: v1alpha1.EndNotStarted, Failure: &failure{
			Code: "start_failed", Message: "Below the level vm the machine of a run and its keeper need two nodes.",
		}})
	}
	if keeperOver(keeper) {
		if p := wordOf(keeper); p != nil {
			r.visited(ctx, p, pods)
			return r.end(ctx, run, *p)
		}
		return r.afterKeeper(ctx, run, ns, address, keeper, agent, policy.Spec)
	}
	if stuck(keeper.DeletionTimestamp, r.Now()) {
		return r.afterKeeper(ctx, run, ns, address, keeper, agent, policy.Spec) // its node does not answer
	}
	if keeper.DeletionTimestamp != nil {
		return ctrl.Result{RequeueAfter: lookAgain}, nil
	}
	if numberOf(keeper) > firstKeeper {
		return ctrl.Result{RequeueAfter: refreshEvery}, nil // it ends the run whatever became of the machine
	}
	if agent == nil && run.Status.State == v1alpha1.StatePreparing {
		// Only here: a machine that is missing in a later state was lost with the work in it, and no second
		// one is made in its place.
		started := policy.Spec
		started.SharedNode = keeper.Annotations[sharedNodeAnnotation] == "true"
		var nodes []string
		if run.Status.Level == v1alpha1.LevelVM {
			if nodes, err = r.stands(ctx, policy, run.Status); err != nil {
				return ctrl.Result{}, err
			}
			// Only those that the keeper was told of: it holds the guest against their kernels.
			told := strings.Split(keeper.Annotations[nodesAnnotation], ",")
			if nodes = slices.DeleteFunc(nodes, func(n string) bool { return !slices.Contains(told, n) }); len(nodes) == 0 {
				return ctrl.Result{}, refuse("not_offered", "No node that the keeper of the run was told of passes the check any more.")
			}
			if keeper.Annotations[rootAnnotation] == "true" && policy.Spec.Root != v1alpha1.RootAllow {
				return ctrl.Result{}, refuse("not_offered", "The ClusterPolicy no longer gives root.")
			}
		}
		folders, err := foldersOf(r.Config.Agents, run.Spec.Program)
		if err != nil {
			return ctrl.Result{}, err
		}
		if err := r.createOnce(ctx, AgentPod(r.Config, keeper, run.Status, started, nodes, folders...)); err != nil {
			return ctrl.Result{}, err
		}
		return ctrl.Result{RequeueAfter: lookAgain}, nil
	}
	if agent != nil && !over(agent) {
		if why := notAsMade(agent, run.Status); why != "" {
			reason := v1alpha1.EndMachineLost
			if run.Status.State == v1alpha1.StatePreparing {
				reason = v1alpha1.EndNotStarted
			}
			return r.end(ctx, run, report{Reason: reason, Failure: &failure{Code: "start_failed", Message: why}})
		}
		if wait, err := r.probe(ctx, ns, pods, keeper); err != nil || wait {
			return ctrl.Result{RequeueAfter: lookAgain}, err
		}
	}
	return r.follow(ctx, run, keeper, agent)
}

// follow reads from the two pods where the run is.
func (r *Runs) follow(ctx context.Context, run *v1alpha1.Run, keeper, agent *corev1.Pod) (ctrl.Result, error) {
	if agent == nil || over(agent) {
		// The keeper sees that the link is gone and ends the run. It gets a while to do so, from the moment
		// of the loss.
		if run.Status.MachineLostAt == nil {
			err := r.status(ctx, run, func(s *v1alpha1.RunStatus) { s.MachineLostAt = &metav1.Time{Time: r.Now()} })
			return ctrl.Result{RequeueAfter: lookAgain}, err
		}
		since := run.Status.MachineLostAt.Time
		if left := since.Add(machineGrace).Sub(r.Now()); left > 0 {
			return ctrl.Result{RequeueAfter: left}, nil
		}
		return r.end(ctx, run, report{Reason: v1alpha1.EndMachineLost, Failure: &failure{
			Code: "machine_lost", Message: "The machine of the program is gone.",
		}})
	}
	if state := reached(keeper, agent); slices.Index(way, state) > slices.Index(way, run.Status.State) {
		err := r.status(ctx, run, func(s *v1alpha1.RunStatus) {
			s.State = state
			if state == v1alpha1.StateRunning {
				s.StartedAt = &metav1.Time{Time: r.Now()}
			}
		})
		return ctrl.Result{RequeueAfter: refreshEvery}, err
	}
	return ctrl.Result{RequeueAfter: r.untilLate(run)}, nil
}

// limits say how long a run may stay in a state, and what it then ended of. From `starting` on the keeper holds the
// limits, since nobody else knows how far the run is.
var limits = map[v1alpha1.RunState]struct {
	most   time.Duration
	report report
}{
	v1alpha1.StatePreparing: {preparingLimit, report{Reason: v1alpha1.EndNotStarted, Failure: &failure{
		Code: "start_failed", Message: "The machine of the run was not ready within 10 minutes.",
	}}},
}

func (r *Runs) untilLate(run *v1alpha1.Run) time.Duration {
	limit, ok := limits[run.Status.State]
	if !ok || run.Status.StateSince == nil {
		return refreshEvery
	}
	left := run.Status.StateSince.Add(limit.most).Sub(r.Now())
	return max(min(left, refreshEvery), time.Second)
}

func (r *Runs) late(ctx context.Context, run *v1alpha1.Run) (ctrl.Result, bool, error) {
	limit, ok := limits[run.Status.State]
	if !ok || run.Status.StateSince == nil || r.Now().Before(run.Status.StateSince.Add(limit.most)) {
		return ctrl.Result{}, false, nil
	}
	// The last look: a keeper that wrote its end is believed before a clock is.
	if ns := NamespaceOf(string(run.UID)); run.Status.Keeper != nil {
		pods, err := r.pods(ctx, ns)
		if err != nil {
			return ctrl.Result{}, true, err
		}
		if k := podOf(pods, keeperPodName); k != nil && keeperOver(k) {
			if p := reportOf(k); p != nil {
				r.visited(ctx, p, pods)
				result, err := r.end(ctx, run, *p)
				return result, true, err
			}
		}
	}
	report := limit.report
	if why := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.KeeperCanStart); why != nil && why.Status == metav1.ConditionFalse && report.Failure != nil {
		report.Failure = &failure{Code: report.Failure.Code, Message: why.Message}
	}
	result, err := r.end(ctx, run, report)
	return result, true, err
}

// visited names who came to the keeper. Without the list of the nodes a node reads as another address.
func (r *Runs) visited(ctx context.Context, p *report, pods []corev1.Pod) {
	if p.visit == nil {
		return
	}
	var nodes corev1.NodeList
	if err := r.Client.List(ctx, &nodes); err != nil {
		nodes.Items = nil
	}
	p.name(pods, nodes.Items)
}

// namespace makes the namespace of a run, or finds it. It is false when it was there and is gone. The
// ceiling on runs is counted here, on the namespaces that are really there, one run after the other.
func (r *Runs) namespace(ctx context.Context, run *v1alpha1.Run, name string) (bool, error) {
	r.places.Lock()
	defer r.places.Unlock()
	ns := &corev1.Namespace{}
	err := r.Live.Get(ctx, client.ObjectKey{Name: name}, ns)
	if err == nil {
		if !ours(ns) || ns.Annotations[runUIDAnnotation] != string(run.UID) {
			return false, refuse("start_failed", "The namespace %s is there and does not belong to this run.", name)
		}
		if ns.DeletionTimestamp != nil {
			return false, nil
		}
		// The status could not be written after the namespace was made. Without it nobody finds the keeper.
		if run.Status.Namespace == "" {
			return true, r.status(ctx, run, func(s *v1alpha1.RunStatus) { s.Namespace = name })
		}
		return true, nil
	}
	if !apierrors.IsNotFound(err) {
		return false, err
	}
	if run.Status.Namespace != "" {
		return false, nil
	}
	var all corev1.NamespaceList
	if err := r.Live.List(ctx, &all, client.MatchingLabels{ManagedLabel: ManagedRun}); err != nil {
		return false, err
	}
	live := 0
	for i := range all.Items {
		if ns := all.Items[i]; ns.DeletionTimestamp == nil && strings.HasPrefix(ns.Name, namespacePrefix) { // the chart's own carry the label too
			live++
		}
	}
	if live >= r.Config.MaxRuns {
		return false, refuse("start_failed", "This cluster runs at most %d runs at once, and as many are running.", r.Config.MaxRuns)
	}
	err = r.Client.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{
		Name: name,
		Labels: map[string]string{
			ManagedLabel: ManagedRun,
			// The guest program needs capabilities that the stricter standards refuse.
			"pod-security.kubernetes.io/enforce": "privileged",
		},
		Annotations: map[string]string{
			runNamespaceAnnotation: run.Namespace, runNameAnnotation: run.Name, runUIDAnnotation: string(run.UID),
		},
	}})
	if err != nil {
		return false, err
	}
	return true, r.status(ctx, run, func(s *v1alpha1.RunStatus) { s.Namespace = name })
}

// ours says whether a namespace is one that the operator made. A label alone is not enough: anybody who
// owns a namespace can put a label on it, and it must not be removed for that.
func ours(ns *corev1.Namespace) bool {
	return ns.Labels[ManagedLabel] == ManagedRun && NamespaceOf(ns.Annotations[runUIDAnnotation]) == ns.Name
}

func (r *Runs) pods(ctx context.Context, ns string) ([]corev1.Pod, error) {
	var list corev1.PodList
	err := r.Live.List(ctx, &list, client.InNamespace(ns))
	return list.Items, err
}

func podOf(pods []corev1.Pod, name string) *corev1.Pod {
	i := slices.IndexFunc(pods, func(p corev1.Pod) bool { return p.Name == name })
	if i < 0 {
		return nil
	}
	return &pods[i]
}

func over(pod *corev1.Pod) bool {
	return pod.Status.Phase == corev1.PodSucceeded || pod.Status.Phase == corev1.PodFailed
}

// keeperOver says whether the keeper of a pod ended. A pod counts as running while a helper still runs, and
// no container of it is started again.
func keeperOver(pod *corev1.Pod) bool {
	return over(pod) || slices.ContainsFunc(pod.Status.ContainerStatuses, func(c corev1.ContainerStatus) bool {
		return c.Name == PartKeeper && c.State.Terminated != nil
	})
}

// stuck says whether something should have been gone for some time. For a pod the time of deletion already
// has its time to end in it.
func stuck(since *metav1.Time, now time.Time) bool {
	return since != nil && now.After(since.Add(stuckLimit))
}

// way is the order of the states of a run that lives. A run never goes back.
var way = []v1alpha1.RunState{v1alpha1.StatePreparing, v1alpha1.StateWaiting, v1alpha1.StateStarting, v1alpha1.StateRunning, v1alpha1.StateEnding}

// reached reads the state from the probes of the two pods. The answers of the machine come from the machine, so they
// are shown to people and nothing is allowed by them: the keeper goes by its link, and the core by the log.
func reached(keeper, agent *corev1.Pod) v1alpha1.RunState {
	started := func(c corev1.ContainerStatus) bool { return c.State.Running != nil && c.Started != nil && *c.Started }
	ready := func(c corev1.ContainerStatus) bool { return started(c) && c.Ready }
	switch {
	case !is(keeper, PartKeeper, started):
		return v1alpha1.StatePreparing
	case !is(keeper, PartKeeper, ready):
		return v1alpha1.StateWaiting // for what a client still has to give
	case !is(agent, PartAgent, started):
		return v1alpha1.StatePreparing
	case !is(agent, PartAgent, ready):
		return v1alpha1.StateStarting
	}
	return v1alpha1.StateRunning
}

func is(pod *corev1.Pod, container string, so func(corev1.ContainerStatus) bool) bool {
	return slices.ContainsFunc(pod.Status.ContainerStatuses, func(c corev1.ContainerStatus) bool { return c.Name == container && so(c) })
}

// together says that below the level vm the first keeper and the machine of a run that has not begun are on one node,
// and that the cluster did not allow this when the run started. A pod without a node is waited for. A run that has begun
// is never ended for this: its work would be lost.
func together(run v1alpha1.RunStatus, keeper, agent *corev1.Pod) bool {
	before := []v1alpha1.RunState{v1alpha1.StatePreparing, v1alpha1.StateWaiting, v1alpha1.StateStarting}
	return run.Level != v1alpha1.LevelVM && slices.Contains(before, run.State) && numberOf(keeper) == firstKeeper &&
		keeper.Annotations[sharedNodeAnnotation] != "true" && agent != nil && agent.Spec.NodeName != "" &&
		keeper.Spec.NodeName == agent.Spec.NodeName
}

// record writes which keeper speaks for the run. The core believes no other.
func (r *Runs) record(ctx context.Context, run *v1alpha1.Run, keeper *corev1.Pod) error {
	now := v1alpha1.KeeperStatus{Number: numberOf(keeper), Key: v1alpha1.Digest(keeper.Annotations[keeperKeyAnnotation]), Node: keeper.Spec.NodeName}
	if run.Status.Keeper != nil && *run.Status.Keeper == now {
		return nil
	}
	if err := r.status(ctx, run, func(s *v1alpha1.RunStatus) { s.Keeper = &now }); err != nil {
		return err
	}
	return r.publish(ctx, run)
}

// lost ends a run whose keeper died without a word, and that gets no other one.
func (r *Runs) lost(ctx context.Context, run *v1alpha1.Run) (ctrl.Result, error) {
	if run.Status.State == v1alpha1.StatePreparing {
		return r.end(ctx, run, report{Reason: v1alpha1.EndNotStarted, Failure: &failure{
			Code: "start_failed", Message: "The keeper of the run ended before the program could start.",
		}})
	}
	return r.end(ctx, run, report{Reason: v1alpha1.EndKeeperLost})
}

// startKeeper starts the one keeper of a run, with the file that tells it the run and with fresh keys.
func (r *Runs) startKeeper(ctx context.Context, run *v1alpha1.Run, ns, address string, given map[string][]byte, policy v1alpha1.ClusterPolicySpec) (ctrl.Result, error) {
	keys, err := r.coreKeys(ctx)
	if err != nil {
		return ctrl.Result{}, err
	}
	core := fingerprint(keys)
	if core == "" {
		// A keeper that cannot tell the core from another one must not send it anything.
		err := r.cannotStart(ctx, run, "NoKeysOfTheCore", "The core has not shown its two keys, so a keeper could not tell it from another one.")
		return ctrl.Result{RequeueAfter: lookAgain}, err
	}
	blocked, err := r.ranges(ctx)
	if err != nil {
		return ctrl.Result{}, err
	}
	mode := policy.Root
	walls, silent, err := r.targets(ctx, policy.OutsideTarget, blocked)
	if err != nil {
		return ctrl.Result{}, err
	}
	if len(silent) > 0 {
		err := r.cannotStart(ctx, run, "NothingWouldBeProven",
			"It could not be proven that the machine reaches nothing but its keeper: "+strings.Join(silent, "; ")+".")
		return ctrl.Result{RequeueAfter: lookAgain}, err
	}
	var machine *isolation
	var may []string
	if run.Status.Level == v1alpha1.LevelVM {
		whole, err := r.policy(ctx)
		if err != nil {
			return ctrl.Result{}, err
		}
		if whole == nil {
			return ctrl.Result{}, errNoPolicy
		}
		if may, err = r.stands(ctx, whole, run.Status); err != nil {
			return ctrl.Result{}, err
		}
		if machine, err = r.isolationOf(ctx, run.Status.RuntimeClass, may); err != nil {
			return ctrl.Result{}, err
		}
	}
	root := asksForRoot(run.Spec)
	if root && rootFor(run.Spec, run.Status.Level, mode) != "" {
		return ctrl.Result{}, refuse("not_offered", "%s", rootFor(run.Spec, run.Status.Level, mode))
	}
	made, err := NewStart(r.Config, ns, run, Facts{Prepared: r.Now().UTC(), Isolation: machine, Root: root, Address: address, Core: core, Walls: walls, Blocked: blocked, Exceptions: policy.GuardExceptions, Policy: policy.Policy,
		Closed: closedOf(r.Config, blocked), Given: given}, policy.SharedNode)
	if err != nil {
		return ctrl.Result{}, err
	}
	if may != nil {
		made.Keeper.Annotations[nodesAnnotation] = strings.Join(may, ",")
	}
	if err := r.create(ctx, run, made); err != nil {
		return ctrl.Result{}, err
	}
	if apimeta.IsStatusConditionFalse(run.Status.Conditions, v1alpha1.KeeperCanStart) {
		if err := r.status(ctx, run, func(s *v1alpha1.RunStatus) {
			apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
				Type: v1alpha1.KeeperCanStart, Status: metav1.ConditionTrue, Reason: "Started",
				Message: "The keeper was started.", LastTransitionTime: metav1.Time{Time: r.Now()},
			})
		}); err != nil {
			return ctrl.Result{}, err
		}
	}
	return ctrl.Result{RequeueAfter: time.Second}, r.record(ctx, run, made.Keeper)
}

func (r *Runs) deletePod(ctx context.Context, pod *corev1.Pod) error {
	if pod.DeletionTimestamp != nil {
		return nil
	}
	return client.IgnoreNotFound(r.Client.Delete(ctx, pod, client.Preconditions{UID: &pod.UID}))
}

// end writes the end first and removes the namespace afterwards, so a crash in between loses nothing.
func (r *Runs) end(ctx context.Context, run *v1alpha1.Run, p report) (ctrl.Result, error) {
	p.doubtful(run, r.Now())
	err := r.status(ctx, run, func(s *v1alpha1.RunStatus) {
		p.write(s)
		s.EndedAt = &metav1.Time{Time: r.Now()}
		if p.own {
			word, why := metav1.ConditionTrue, "LogWhole"
			if p.broken {
				word, why = metav1.ConditionFalse, "LogBroken"
			}
			apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
				Type: v1alpha1.KeeperWord, Status: word, Reason: why,
				Message: "The keeper of the run told this end.", LastTransitionTime: metav1.Time{Time: r.Now()},
			})
		}
		if p.broken {
			apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
				Type: v1alpha1.LogWhole, Status: metav1.ConditionFalse, Reason: "Broken",
				Message: "The keeper could not keep the whole log of this run.", LastTransitionTime: metav1.Time{Time: r.Now()},
			})
		}
	})
	return ctrl.Result{RequeueAfter: time.Second}, err
}

// ended keeps the object for a day, so that a late repeat of the same request starts nothing.
func (r *Runs) ended(ctx context.Context, run *v1alpha1.Run, ns string) (ctrl.Result, error) {
	left, err := r.clear(ctx, ns, string(run.UID))
	if err != nil {
		return ctrl.Result{}, err
	}
	if err := r.publish(ctx, run); err != nil {
		return ctrl.Result{}, err
	}
	if left.held != "" {
		now := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.NamespaceRemoved)
		if now == nil || now.Status != metav1.ConditionFalse || now.Message != left.held {
			err = r.status(ctx, run, r.held(left.held))
		}
		return ctrl.Result{RequeueAfter: refreshEvery}, err
	}
	if !left.gone {
		return ctrl.Result{RequeueAfter: lookAgain}, nil
	}
	if left.leaving != "" {
		now := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.NamespaceRemoved)
		if now == nil || now.Status != metav1.ConditionFalse || now.Message != left.leaving {
			if err := r.status(ctx, run, func(s *v1alpha1.RunStatus) {
				apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
					Type: v1alpha1.NamespaceRemoved, Status: metav1.ConditionFalse, Reason: "NamespaceDoesNotGo",
					Message: left.leaving, LastTransitionTime: metav1.Time{Time: r.Now()},
				})
			}); err != nil {
				return ctrl.Result{}, err
			}
		}
	} else if apimeta.IsStatusConditionFalse(run.Status.Conditions, v1alpha1.NamespaceRemoved) {
		if err := r.status(ctx, run, func(s *v1alpha1.RunStatus) {
			apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
				Type: v1alpha1.NamespaceRemoved, Status: metav1.ConditionTrue, Reason: "Removed",
				Message: "The namespace of the run is gone.", LastTransitionTime: metav1.Time{Time: r.Now()},
			})
		}); err != nil {
			return ctrl.Result{}, err
		}
	}
	stays := left.leaving != ""
	if run.Status.EndedAt != nil {
		if left := run.Status.EndedAt.Add(keptAfterEnd).Sub(r.Now()); left > 0 {
			if stays {
				left = min(left, refreshEvery) // to see it go
			}
			return ctrl.Result{RequeueAfter: left}, nil
		}
	}
	return ctrl.Result{}, client.IgnoreNotFound(r.Client.Delete(ctx, run, client.Preconditions{UID: &run.UID}))
}

// held writes why the namespace stays.
func (r *Runs) held(why string) func(*v1alpha1.RunStatus) {
	return func(s *v1alpha1.RunStatus) {
		apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
			Type: v1alpha1.NamespaceRemoved, Status: metav1.ConditionFalse, Reason: "PodDoesNotEnd",
			Message: why, LastTransitionTime: metav1.Time{Time: r.Now()},
		})
	}
}

// removed is a Run that somebody deleted. The keeper gets the time to collect the result and to write
// the end; then all goes, and the object last.
func (r *Runs) removed(ctx context.Context, run *v1alpha1.Run, ns string) (ctrl.Result, error) {
	if !controllerutil.ContainsFinalizer(run, finalizer) {
		return ctrl.Result{}, nil
	}
	left, err := r.clear(ctx, ns, string(run.UID))
	if err != nil {
		return ctrl.Result{}, err
	}
	if left.held != "" && !run.Status.State.Ended() {
		// Whoever waits for this run sees its end. In the next round the Run goes, and Leftovers looks after
		// the namespace.
		lost := report{Reason: left.reason}
		return ctrl.Result{RequeueAfter: lookAgain}, r.status(ctx, run, func(s *v1alpha1.RunStatus) {
			lost.write(s)
			s.EndedAt = &metav1.Time{Time: r.Now()}
			r.held(left.held)(s)
		})
	}
	if !left.gone && left.held == "" {
		if s := run.Status.State; s != "" && s != v1alpha1.StateEnding && !s.Ended() {
			err = r.status(ctx, run, func(s *v1alpha1.RunStatus) { s.State = v1alpha1.StateEnding })
		}
		return ctrl.Result{RequeueAfter: lookAgain}, err
	}
	if err := r.forget(ctx, string(run.UID)); err != nil {
		return ctrl.Result{}, err
	}
	before := run.DeepCopy()
	controllerutil.RemoveFinalizer(run, finalizer)
	return ctrl.Result{}, client.IgnoreNotFound(r.Client.Patch(ctx, run, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{})))
}

// forget removes what the core reads about a run.
func (r *Runs) forget(ctx context.Context, uid string) error {
	return client.IgnoreNotFound(r.Client.Delete(ctx, config(r.Config.System, systemRunPrefix+uid, nil)))
}

// remains is what clear left: nothing, a namespace that has to stay and why, or something that is on its way.
type remains struct {
	gone bool
	held string
	// leaving says that a namespace is on its way out for too long: the Run does not wait for it, but it is there.
	leaving string
	// reason is what the dead node took, for a run that has no end yet.
	reason v1alpha1.EndReason
}

// clear removes the keeper with its time to end, then every other pod, and the namespace only when no pod is
// left. Before Kubernetes 1.33 a namespace may lose its NetworkPolicies before its pods (CVE-2024-7598), and
// the program would have an open network for that time.
func (r *Runs) clear(ctx context.Context, name, uid string) (remains, error) {
	ns := &corev1.Namespace{}
	if err := r.Live.Get(ctx, client.ObjectKey{Name: name}, ns); err != nil {
		return remains{gone: apierrors.IsNotFound(err)}, client.IgnoreNotFound(err)
	}
	if !ours(ns) || ns.Annotations[runUIDAnnotation] != uid {
		return remains{gone: true}, nil // not a thing of this run: left alone
	}
	if ns.DeletionTimestamp != nil {
		// The cluster removes it as soon as it can. A pod on a dead node must not hold the Run for that.
		out := remains{gone: stuck(ns.DeletionTimestamp, r.Now())}
		if out.gone {
			out.leaving = fmt.Sprintf("The run is over, but its namespace %s does not go. What is in it stays, a copy of a key too: "+
				"revoke such a key at its provider, or remove the node that does not answer from the cluster.", name)
			log.FromContext(ctx).Error(errors.New(out.leaving), "a namespace stays", "namespace", name)
		}
		return out, nil
	}
	pods, err := r.pods(ctx, name)
	if err != nil {
		return remains{}, err
	}
	collecting := func(p corev1.Pod) bool {
		return p.Labels[PartLabel] == PartKeeper && !keeperOver(&p) && !stuck(p.DeletionTimestamp, r.Now())
	}
	first := slices.ContainsFunc(pods, collecting)
	waiting, dead, reason := false, "", v1alpha1.EndMachineLost
	for i := range pods {
		p := &pods[i]
		if first && !collecting(*p) {
			continue // the keeper still collects from the machine
		}
		if stuck(p.DeletionTimestamp, r.Now()) {
			dead = p.Name
			if p.Labels[PartLabel] == PartKeeper {
				reason = v1alpha1.EndKeeperLost
			}
			continue
		}
		waiting = true
		if err := r.deletePod(ctx, p); err != nil {
			return remains{}, err
		}
	}
	if waiting {
		return remains{}, nil
	}
	if dead != "" {
		version, err := r.Version(ctx)
		if err != nil {
			return remains{}, err
		}
		if !podsGoFirst(version) {
			why := fmt.Sprintf("The run is over, but its pod %s does not end: its node does not answer. The namespace %s stays until the pod is gone, "+
				"because Kubernetes before 1.33 could open the network of the program while it removes the namespace. "+
				"Bring the node back, or remove it from the cluster.", dead, name)
			log.FromContext(ctx).Error(errors.New(why), "a namespace stays", "namespace", name, "pod", dead, "kubernetes", version)
			return remains{held: why, reason: reason}, nil
		}
	}
	return remains{}, client.IgnoreNotFound(r.Client.Delete(ctx, ns, client.Preconditions{UID: &ns.UID}))
}

// podsGoFirst says whether this Kubernetes removes the pods of a namespace before its NetworkPolicies. A
// version that nobody can read counts as an old one.
func podsGoFirst(kubernetes string) bool {
	v, err := version.ParseGeneric(kubernetes)
	return err == nil && v.AtLeast(version.MajorMinor(1, 33))
}

func (r *Runs) status(ctx context.Context, run *v1alpha1.Run, change func(*v1alpha1.RunStatus)) error {
	before := run.DeepCopy()
	change(&run.Status)
	if run.Status.State != before.Status.State {
		now := metav1.Time{Time: r.Now()}
		run.Status.StateSince = &now
	}
	return r.Client.Status().Patch(ctx, run, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{}))
}

// idLabel begins what the random part of a run id is counted over.
const idLabel = "aviary-run-id/v1\n"

// runID makes `run_` and a ULID out of the object itself: 48 bits of its creation time and 80 bits of SHA-256 over its uid.
// So a Run that lost its status gets the id it had, and the core knows it. The id is no secret.
func runID(run *v1alpha1.Run) (v1alpha1.RunID, error) {
	const letters = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	if run.UID == "" || run.CreationTimestamp.IsZero() {
		return "", errors.New("the API server gave a Run without a uid or a creation time")
	}
	var raw [16]byte
	ms := uint64(run.CreationTimestamp.UnixMilli())
	for i := range 6 {
		raw[i] = byte(ms >> (40 - 8*i))
	}
	sum := sha256.Sum256([]byte(idLabel + string(run.UID)))
	copy(raw[6:], sum[:])
	out := make([]byte, 26)
	for i := range out {
		// 26 letters of 5 bits are 130 bits; the first two are zero.
		v := 0
		for bit := i*5 - 2; bit < i*5+3; bit++ {
			v <<= 1
			if bit >= 0 {
				v |= int(raw[bit/8]>>(7-bit%8)) & 1
			}
		}
		out[i] = letters[v]
	}
	return v1alpha1.RunID("run_" + string(out)), nil
}

func cut(s string, most int) string {
	if len(s) <= most {
		return s
	}
	r := []rune(s)
	for len(string(r)) > most {
		r = r[:len(r)-1]
	}
	return string(r)
}

func hostPort(host string, port int) string { return net.JoinHostPort(host, strconv.Itoa(port)) }
