package runs

import (
	"context"
	"crypto/sha512"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

var digestForm = regexp.MustCompile(`^sha384:[0-9a-f]{96}$`)

// Accesses removes a RunAccess when its time is over or its Run is gone.
type Accesses struct{ *Runs }

// Reconcile looks at one RunAccess.
func (r *Accesses) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	a := &v1alpha1.RunAccess{}
	if err := r.Client.Get(ctx, req.NamespacedName, a); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	left := a.ExpiresAt().Sub(r.Now())
	from, err := r.since(ctx)
	var open *NotHeld
	if err != nil && !errors.As(err, &open) {
		return ctrl.Result{}, err
	}
	if err == nil && a.CreationTimestamp.Time.Before(from) {
		left = 0 // nobody checked who made it
	}
	if left > 0 && a.Spec.Run != nil {
		run := &v1alpha1.Run{}
		err := r.Live.Get(ctx, client.ObjectKey{Namespace: a.Namespace, Name: a.Spec.Run.Name}, run)
		if client.IgnoreNotFound(err) != nil {
			return ctrl.Result{}, err
		}
		if err != nil || string(run.UID) != a.Spec.Run.UID {
			left = 0
		}
	}
	if left > 0 {
		return ctrl.Result{RequeueAfter: left}, nil
	}
	return ctrl.Result{}, client.IgnoreNotFound(r.Client.Delete(ctx, a, client.Preconditions{UID: &a.UID}))
}

// Leftovers removes the namespace of a Run that is gone. A finalizer keeps the two together, but whoever
// may change a Run can take the finalizer off.
type Leftovers struct{ *Runs }

// Reconcile looks at one namespace with the label of the operator.
func (r *Leftovers) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	ns := &corev1.Namespace{}
	if err := r.Live.Get(ctx, req.NamespacedName, ns); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if !ours(ns) {
		return ctrl.Result{}, nil
	}
	uid := ns.Annotations[runUIDAnnotation]
	run := &v1alpha1.Run{}
	key := client.ObjectKey{Namespace: ns.Annotations[runNamespaceAnnotation], Name: ns.Annotations[runNameAnnotation]}
	err := r.Live.Get(ctx, key, run)
	if err == nil && string(run.UID) == uid {
		if run.DeletionTimestamp != nil {
			return ctrl.Result{RequeueAfter: refreshEvery}, nil // it may go before its namespace can
		}
		return ctrl.Result{RequeueAfter: time.Hour}, nil
	}
	if client.IgnoreNotFound(err) != nil {
		return ctrl.Result{}, err
	}
	if err := r.forget(ctx, uid); err != nil {
		return ctrl.Result{}, err
	}
	left, err := r.clear(ctx, ns.Name, uid)
	if err != nil || left.gone {
		return ctrl.Result{}, err
	}
	if left.held != "" {
		return ctrl.Result{RequeueAfter: refreshEvery}, nil
	}
	return ctrl.Result{RequeueAfter: lookAgain}, nil
}

// Place keeps the status of the ClusterPolicy true, and tells the core who may read ended runs.
type Place struct{ *Runs }

// Reconcile looks at the one ClusterPolicy.
func (r *Place) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	policy := &v1alpha1.ClusterPolicy{}
	if err := r.Client.Get(ctx, req.NamespacedName, policy); err != nil {
		if !apierrors.IsNotFound(err) || req.Name != v1alpha1.ClusterPolicyName {
			return ctrl.Result{}, client.IgnoreNotFound(err)
		}
		// No policy: nobody reads the runs of others.
		return ctrl.Result{RequeueAfter: refreshEvery}, r.readers(ctx, nil)
	}
	if policy.Name != v1alpha1.ClusterPolicyName {
		return ctrl.Result{}, nil
	}
	if err := r.readers(ctx, policy.Spec.Readers); err != nil {
		return ctrl.Result{}, err
	}
	status := v1alpha1.ClusterPolicyStatus{MaxRuns: int32(r.Config.MaxRuns)}
	for _, l := range policy.Spec.Levels {
		there, err := r.runtimeClassThere(ctx, l.RuntimeClass)
		if err != nil {
			return ctrl.Result{}, err
		}
		if there {
			status.Levels = append(status.Levels, l.Name)
		}
	}
	keys, err := r.coreKeys(ctx)
	if err != nil {
		return ctrl.Result{}, err
	}
	if status.CoreKeys = keys; keys == nil {
		// The core is not there yet, or wrote something else. Keys that people confirmed do not go for that.
		status.CoreKeys = policy.Status.CoreKeys
	}
	status.CoreFingerprint = fingerprint(status.CoreKeys)
	// What keeps the check from its nodes keeps nothing else of the status from being written. The old reports stay
	// and grow old.
	nodes, busy, failed := r.checkNodes(ctx, policy)
	if failed != nil {
		nodes, busy = policy.Status.Nodes, false
	}
	status.Nodes = nodes
	before := policy.DeepCopy()
	policy.Status = status
	err = r.Client.Status().Patch(ctx, policy, client.MergeFromWithOptions(before, client.MergeFromWithOptimisticLock{}))
	if err == nil {
		err = failed
	}
	if busy {
		return ctrl.Result{RequeueAfter: lookAgain}, err
	}
	return ctrl.Result{RequeueAfter: refreshEvery}, err
}

func (r *Place) readers(ctx context.Context, readers []v1alpha1.Reader) error {
	if readers == nil {
		readers = []v1alpha1.Reader{}
	}
	// The core reads the accesses in its own namespace itself. It takes none from before this time, and none
	// at all when it is empty.
	since := ""
	from, err := r.since(ctx)
	var open *NotHeld
	switch {
	case err == nil:
		since = from.UTC().Format(time.RFC3339)
	case !errors.As(err, &open):
		return err
	}
	return applyTo(ctx, r.Client, config(r.Config.System, placeConfig, map[string]string{
		"readers.json": asJSON(readers), "trusted_since": since,
	}))
}

// fingerprint stands for both seal keys of the core together. It is the text that a client and a keeper pin
// (go/core/SPEC.md). It is empty unless both are there.
func fingerprint(keys []v1alpha1.CoreKey) v1alpha1.Digest {
	text := map[string]string{"schema": "aviary-core-keys/v1"}
	for _, k := range keys {
		text[strings.ToLower(k.Alg)] = string(k.KeyID)
	}
	if len(text) != 3 {
		return ""
	}
	// The names are sorted and nothing needs an escape, so this is the canonical form of the record contract.
	return v1alpha1.Digest(fmt.Sprintf("sha384:%x", sha512.Sum384([]byte(asJSON(text)))))
}

// coreKeys reads the fingerprints that the core published. The core has no right on the ClusterPolicy.
func (r *Runs) coreKeys(ctx context.Context) ([]v1alpha1.CoreKey, error) {
	from := &corev1.ConfigMap{}
	if err := r.Live.Get(ctx, client.ObjectKey{Namespace: r.Config.System, Name: coreKeysConfig}, from); err != nil {
		return nil, client.IgnoreNotFound(err)
	}
	var keys []struct {
		Alg   string          `json:"alg"`
		KeyID v1alpha1.Digest `json:"key_id"`
	}
	if json.Unmarshal([]byte(from.Data["keys.json"]), &keys) != nil || len(keys) != 2 {
		return nil, nil
	}
	var out []v1alpha1.CoreKey
	for _, k := range keys {
		known := k.Alg == "ML-DSA-87" || k.Alg == "ECDSA-P384-SHA384"
		twice := slices.ContainsFunc(out, func(o v1alpha1.CoreKey) bool { return o.Alg == k.Alg })
		if !known || twice || !digestForm.MatchString(string(k.KeyID)) {
			return nil, nil
		}
		out = append(out, v1alpha1.CoreKey{Alg: k.Alg, KeyID: k.KeyID})
	}
	return out, nil
}
