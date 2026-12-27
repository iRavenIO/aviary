package runs

import (
	"context"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	nodev1 "k8s.io/api/node/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"
)

// Scheme knows the kinds of Kubernetes and of Aviary.
func Scheme() (*runtime.Scheme, error) {
	s := runtime.NewScheme()
	if err := clientscheme.AddToScheme(s); err != nil {
		return nil, err
	}
	return s, v1alpha1.AddToScheme(s)
}

// Cache says what the operator keeps in memory: of namespaces and pods only its own. Secrets and
// ConfigMaps are never listed or watched.
func Cache() cache.Options {
	managed := labels.SelectorFromSet(labels.Set{ManagedLabel: ManagedRun})
	parts, err := labels.Parse(PartLabel + " in (" + PartKeeper + "," + PartAgent + "," + PartProbe + ")")
	if err != nil {
		panic(err) // a constant
	}
	return cache.Options{ByObject: map[client.Object]cache.ByObject{
		&corev1.Namespace{}: {Label: managed},
		&corev1.Pod{}:       {Label: parts},
	}}
}

// Uncached are the kinds that are always asked at the API server.
func Uncached() []client.Object {
	return []client.Object{&corev1.Secret{}, &corev1.ConfigMap{}, &corev1.Service{}, &nodev1.RuntimeClass{}}
}

// SetUp adds the four loops to the manager.
func (r *Runs) SetUp(mgr ctrl.Manager) error {
	// A pod leads to its namespace, and the namespace names the Run.
	fromPod := handler.EnqueueRequestsFromMapFunc(func(ctx context.Context, o client.Object) []reconcile.Request {
		ns := &corev1.Namespace{}
		if r.Client.Get(ctx, client.ObjectKey{Name: o.GetNamespace()}, ns) != nil {
			return nil
		}
		return ofNamespace(ns)
	})
	fromNamespace := handler.EnqueueRequestsFromMapFunc(func(_ context.Context, o client.Object) []reconcile.Request {
		return ofNamespace(o)
	})
	fromAccess := handler.EnqueueRequestsFromMapFunc(func(_ context.Context, o client.Object) []reconcile.Request {
		a, ok := o.(*v1alpha1.RunAccess)
		if !ok || a.Spec.Run == nil {
			return nil
		}
		return []reconcile.Request{{NamespacedName: types.NamespacedName{Namespace: a.Namespace, Name: a.Spec.Run.Name}}}
	})
	if err := ctrl.NewControllerManagedBy(mgr).Named("runs").For(&v1alpha1.Run{}).
		Watches(&corev1.Pod{}, fromPod).
		Watches(&corev1.Namespace{}, fromNamespace).
		Watches(&v1alpha1.RunAccess{}, fromAccess).
		WithOptions(controller.Options{MaxConcurrentReconciles: 4}).Complete(r); err != nil {
		return err
	}
	if err := ctrl.NewControllerManagedBy(mgr).Named("accesses").For(&v1alpha1.RunAccess{}).Complete(&Accesses{r}); err != nil {
		return err
	}
	if err := ctrl.NewControllerManagedBy(mgr).Named("leftovers").For(&corev1.Namespace{}).
		Watches(&corev1.Pod{}, handler.EnqueueRequestsFromMapFunc(func(_ context.Context, o client.Object) []reconcile.Request {
			return []reconcile.Request{{NamespacedName: types.NamespacedName{Name: o.GetNamespace()}}}
		})).Complete(&Leftovers{r}); err != nil {
		return err
	}
	return ctrl.NewControllerManagedBy(mgr).Named("place").
		For(&v1alpha1.ClusterPolicy{}, builder.WithPredicates(predicate.GenerationChangedPredicate{})).
		Complete(&Place{r})
}

func ofNamespace(o client.Object) []reconcile.Request {
	a := o.GetAnnotations()
	if a[runNameAnnotation] == "" {
		return nil
	}
	return []reconcile.Request{{NamespacedName: types.NamespacedName{Namespace: a[runNamespaceAnnotation], Name: a[runNameAnnotation]}}}
}
