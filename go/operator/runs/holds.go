package runs

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	admissionv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// Guard asks the API server whether the rules of the cluster hold: the one that stamps who created a Run,
// and the two that hold the operator itself. A policy that was removed, or has no binding, would let
// everything through in silence, so the operator tries what they forbid, as a dry run that writes nothing.
// While one of them does not hold, no run starts.
type Guard struct {
	Client client.Client
	// Live asks the API server and no cache.
	Live   client.Reader
	System string
	Now    func() time.Time

	mu    sync.Mutex
	held  time.Time
	since time.Time
}

const (
	heldFor = time.Minute
	// settle is how long after its creation the rule aviary-runs may still be unknown to an API server.
	settle    = time.Minute
	runsRule  = "aviary-runs"
	selfTest  = "self-test"
	otherTest = "aviary-self-test"
)

// NotHeld says that a rule of the cluster does not hold, or that nobody can tell.
type NotHeld struct{ message string }

func (n *NotHeld) Error() string { return n.message }

var refusedBy = regexp.MustCompile(`ValidatingAdmissionPolicy '([^']+)'`)

// Check gives an error unless all three rules refused what they have to refuse, now or in the last minute.
// The time it gives is that from which the rule aviary-runs has been there without a gap: nobody checked
// what others made before.
func (g *Guard) Check(ctx context.Context) (time.Time, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	since, err := g.from(ctx)
	if err != nil {
		return time.Time{}, err
	}
	if since.Equal(g.since) && !g.held.IsZero() && g.Now().Sub(g.held) < heldFor {
		return since, nil
	}
	forged := &v1alpha1.Run{
		ObjectMeta: metav1.ObjectMeta{Namespace: g.System, Name: selfTest},
		Spec: v1alpha1.RunSpec{
			CreatedBy:   "somebody-else",
			Program:     v1alpha1.Program{Kind: "command", Argv: []v1alpha1.Argument{"true"}},
			Interaction: "none", Life: "task",
		},
	}
	// Each of these is wrong by its name alone. An administrator may hold the operator to its own namespace and to namespaces with
	// its label by rules of his own. Those rules let all three through, so only ours can refuse them.
	for _, try := range []struct {
		rule, what string
		obj        client.Object
	}{
		{runsRule, "Run " + g.System + "/" + selfTest, forged},
		{"aviary-operator", "ConfigMap " + g.System + "/" + otherTest, &corev1.ConfigMap{ObjectMeta: meta(g.System, otherTest)}},
		{"aviary-namespaces", "Namespace " + otherTest, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: otherTest, Labels: map[string]string{ManagedLabel: "true"}}}},
	} {
		if err := answered(try.rule, try.what, g.Client.Create(ctx, try.obj, client.DryRunAll)); err != nil {
			g.held = time.Time{}
			return time.Time{}, err
		}
	}
	g.held, g.since = g.Now(), since
	return since, nil
}

// answered reads what the API server said to a dry run that the rule has to refuse.
func answered(rule, what string, err error) error {
	if err == nil {
		return &NotHeld{fmt.Sprintf("the rule %s of the cluster does not hold: it let a forbidden object through", rule)}
	}
	if m := refusedBy.FindStringSubmatch(err.Error()); m != nil {
		if m[1] == rule {
			return nil
		}
		return &NotHeld{fmt.Sprintf("the policy %s of this cluster refused the dry run of the %s before the rule %s could: exempt that object from %s", m[1], what, rule, m[1])}
	}
	var status apierrors.APIStatus
	if !errors.As(err, &status) || status.Status().Code >= 500 || status.Status().Code == 429 {
		return err // the API server had a bad moment: ask again
	}
	return &NotHeld{fmt.Sprintf("something other than the rule %s refused the dry run of the %s: %v", rule, what, err)}
}

// from reads when the rule aviary-runs and its binding were made, whichever is later.
func (g *Guard) from(ctx context.Context) (time.Time, error) {
	var out time.Time
	for _, o := range []client.Object{&admissionv1.ValidatingAdmissionPolicy{}, &admissionv1.ValidatingAdmissionPolicyBinding{}} {
		err := g.Live.Get(ctx, client.ObjectKey{Name: runsRule}, o)
		if apierrors.IsNotFound(err) || err == nil && o.GetDeletionTimestamp() != nil {
			return out, &NotHeld{fmt.Sprintf("the rule %s or its binding is not in this cluster", runsRule)}
		}
		if err != nil {
			return out, err
		}
		if at := o.GetCreationTimestamp().Add(settle); at.After(out) {
			out = at
		}
	}
	return out, nil
}
