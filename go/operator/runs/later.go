package runs

import (
	"context"
	"fmt"
	"slices"
	"strconv"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	ctrl "sigs.k8s.io/controller-runtime"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
)

// numberOf is which keeper of its run a pod is. It is written by the operator alone.
func numberOf(keeper *corev1.Pod) int32 {
	n, err := strconv.ParseInt(keeper.Annotations[numberAnnotation], 10, 32)
	if err != nil || n < firstKeeper {
		return firstKeeper
	}
	return int32(n)
}

// wordOf is the end that a keeper told. A later keeper that could not begin tells nothing about the run.
func wordOf(keeper *corev1.Pod) *report {
	p := reportOf(keeper)
	if p != nil && numberOf(keeper) > firstKeeper && p.Reason == v1alpha1.EndNotStarted {
		return nil
	}
	return p
}

// create writes the Secrets of a start and then its keeper. The name of the pod is the same for all keepers of a run, so
// the API server refuses a second one while the pod of the last is there. The copy of the run's values has one name for
// all tries, so a start that is tried again leaves no second one: the first value read holds.
func (r *Runs) create(ctx context.Context, run *v1alpha1.Run, made Start) error {
	if len(r.Config.PullLogin) > 0 {
		if err := r.createOnce(ctx, pullSecretOf(r.Config, made.Keeper.Namespace)); err != nil {
			return err
		}
	}
	for _, o := range made.Secrets {
		tried := false
		if o.Name == givenSecret {
			// Written down before the copy is made: a crash in between costs nothing.
			if tried = apimeta.IsStatusConditionTrue(run.Status.Conditions, v1alpha1.KeyCopied); !tried {
				if err := r.status(ctx, run, func(s *v1alpha1.RunStatus) {
					apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
						Type: v1alpha1.KeyCopied, Status: metav1.ConditionTrue, Reason: "Copying",
						Message: "The values of this run are copied into its namespace.", LastTransitionTime: metav1.Time{Time: r.Now()},
					})
				}); err != nil {
					return err
				}
			}
		}
		if err := r.Client.Create(ctx, o); err != nil {
			if o.Name == givenSecret && apierrors.IsAlreadyExists(err) {
				if tried {
					continue
				}
				return refuse("start_failed", "The namespace of the run has a Secret %q that Aviary did not make.", o.Name)
			}
			if apierrors.IsInvalid(err) || apierrors.IsRequestEntityTooLargeError(err) {
				return refuse("start_failed", "The request of this run is too large for the cluster.")
			}
			// What the API server says about a Secret can quote it, so only its reason goes on.
			return fmt.Errorf("the API server did not take the Secret %s: %q", o.Name, apierrors.ReasonForError(err))
		}
	}
	return r.Client.Create(ctx, made.Keeper)
}

// afterKeeper goes on with a run whose keeper is gone without a word, or whose pod does not go. When the keeper is gone for
// certain, the next one collects the result and writes the end. keeper is nil when its pod is no longer there.
func (r *Runs) afterKeeper(ctx context.Context, run *v1alpha1.Run, ns, address string, keeper, agent *corev1.Pod, policy v1alpha1.ClusterPolicySpec) (ctrl.Result, error) {
	switch {
	case run.Spec.Stop:
		return r.end(ctx, run, report{Reason: v1alpha1.EndStopped})
	case run.Status.State == v1alpha1.StatePreparing, run.Status.Keeper.Number >= mostKeepers, agent == nil || over(agent):
		return r.lost(ctx, run) // no program ran, enough were tried, or nothing is left to collect
	}
	silent, err := r.silent(ctx, run.Status.Keeper.Node)
	if err != nil {
		return ctrl.Result{}, err
	}
	stays := keeper != nil && stuck(keeper.DeletionTimestamp, r.Now())
	if stays || silent && (keeper == nil || !seenToEnd(keeper)) {
		return r.wait(ctx, run)
	}
	if keeper != nil {
		return ctrl.Result{RequeueAfter: lookAgain}, r.deletePod(ctx, keeper)
	}
	keys, err := r.coreKeys(ctx)
	if err != nil {
		return ctrl.Result{}, err
	}
	core := fingerprint(keys)
	if core == "" {
		err := r.cannotStart(ctx, run, "NoKeysOfTheCore", "The core has not shown its two keys, so a keeper could not tell it from another one.")
		return ctrl.Result{RequeueAfter: lookAgain}, err
	}
	blocked, err := r.ranges(ctx)
	if err != nil {
		return ctrl.Result{}, err
	}
	made, err := LaterStart(r.Config, ns, run, Facts{Address: address, Core: core, Blocked: blocked}, agent, run.Status.Keeper.Number+1, policy.SharedNode)
	if err != nil {
		return ctrl.Result{}, err
	}
	if err := r.create(ctx, run, made); err != nil {
		return ctrl.Result{}, err
	}
	if err := r.answers(ctx, run, metav1.ConditionTrue, "NextKeeper", "A later keeper collects the result and writes the end."); err != nil {
		return ctrl.Result{}, err
	}
	return ctrl.Result{RequeueAfter: lookAgain}, r.record(ctx, run, made.Keeper)
}

// seenToEnd says that the kubelet saw the keeper end. The phase of a pod can also come from somebody who only gave up on
// its node.
func seenToEnd(pod *corev1.Pod) bool {
	return is(pod, PartKeeper, func(c corev1.ContainerStatus) bool { return c.State.Terminated != nil })
}

// silent says whether a node may still run what the cluster no longer sees. One that was removed from the cluster is not
// silent: whoever removed it vouches for it. Without a name any node can be the one.
func (r *Runs) silent(ctx context.Context, name string) (bool, error) {
	var nodes corev1.NodeList
	if err := r.Client.List(ctx, &nodes); err != nil {
		return false, err
	}
	return slices.ContainsFunc(nodes.Items, func(n corev1.Node) bool {
		return (name == "" || n.Name == name) && !slices.ContainsFunc(n.Status.Conditions, func(c corev1.NodeCondition) bool {
			return c.Type == corev1.NodeReady && c.Status == corev1.ConditionTrue
		})
	}), nil
}

// wait tells that nobody knows whether the keeper still works. A kubelet holds the time of a pod also when it is cut
// off, so after that time the keeper is gone, and most likely the machine too.
func (r *Runs) wait(ctx context.Context, run *v1alpha1.Run) (ctrl.Result, error) {
	now := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.KeeperAnswers)
	if now != nil && now.Status == metav1.ConditionFalse && r.Now().After(now.LastTransitionTime.Add(podLimit)) {
		return r.lost(ctx, run)
	}
	return ctrl.Result{RequeueAfter: refreshEvery}, r.answers(ctx, run, metav1.ConditionFalse, "NodeIsSilent", fmt.Sprintf(
		"The keeper of this run may still work, but its node %s does not answer, or its pod does not go. No other keeper starts until the pod is gone. Bring the node back, or remove it from the cluster.", run.Status.Keeper.Node))
}

func (r *Runs) answers(ctx context.Context, run *v1alpha1.Run, is metav1.ConditionStatus, reason, why string) error {
	if now := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.KeeperAnswers); now != nil && now.Status == is && now.Message == why {
		return nil
	}
	return r.status(ctx, run, func(s *v1alpha1.RunStatus) {
		apimeta.SetStatusCondition(&s.Conditions, metav1.Condition{
			Type: v1alpha1.KeeperAnswers, Status: is, Reason: reason, Message: why, LastTransitionTime: metav1.Time{Time: r.Now()},
		})
	})
}
