package runs

import (
	"context"
	"strings"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// KeySource gives the value that a Run names and the hosts that its store allows for it. hosts is nil when the store
// has no list at all, and empty when it has one with nothing in it. It gives a value only when the store allows the
// use, and its errors never hold one.
type KeySource interface {
	Key(ctx context.Context, at v1alpha1.SecretKey) (value []byte, hosts []string, err error)
}

// secretsBeside reads the Kubernetes Secrets of the Run's namespace, each once. The owner of the namespace gives the
// operator the right to read a Secret by its name; each Secret has to allow the use by itself.
type secretsBeside struct {
	live      client.Reader
	namespace string
	seen      map[string]*corev1.Secret
}

// Key implements KeySource.
func (b secretsBeside) Key(ctx context.Context, at v1alpha1.SecretKey) ([]byte, []string, error) {
	s := b.seen[at.Name]
	if s == nil {
		s = &corev1.Secret{}
		err := b.live.Get(ctx, client.ObjectKey{Namespace: b.namespace, Name: at.Name}, s)
		switch {
		case apierrors.IsNotFound(err):
			return nil, nil, refuse("start_failed", "There is no Secret %q beside the Run.", at.Name)
		case apierrors.IsForbidden(err):
			return nil, nil, refuse("start_failed", "Aviary has no right to read the Secret %q. The owner of the namespace gives it.", at.Name)
		case err != nil:
			return nil, nil, err
		}
		b.seen[at.Name] = s
	}
	if s.Labels[v1alpha1.AllowLabel] != v1alpha1.AllowUse {
		return nil, nil, refuse("start_failed", "The Secret %q does not allow the use: it lacks the label %s=%s.", at.Name, v1alpha1.AllowLabel, v1alpha1.AllowUse)
	}
	v, ok := s.Data[at.Key]
	if !ok || len(v) == 0 {
		return nil, nil, refuse("start_failed", "The Secret %q has no value %q.", at.Name, at.Key)
	}
	var hosts []string
	if list, has := s.Annotations[v1alpha1.HostsAnnotation]; has {
		hosts = []string{}
		for h := range strings.SplitSeq(list, ",") {
			if h = strings.TrimSpace(h); h != "" {
				hosts = append(hosts, h)
			}
		}
	}
	return v, hosts, nil
}
