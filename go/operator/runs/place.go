package runs

import (
	"context"
	"fmt"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	nodev1 "k8s.io/api/node/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// refusal is a reason for which a run ends as `failed`. Trying again would not help.
type refusal struct{ code, message string }

func (r *refusal) Error() string { return r.message }

func refuse(code, form string, args ...any) error {
	return &refusal{code, fmt.Sprintf(form, args...)}
}

// choice is what the ClusterPolicy gives to one run.
type choice struct {
	level        v1alpha1.Level
	runtimeClass string
	image        v1alpha1.ImageOffer
}

// write keeps the choice in the status before anything is made of it. What the keeper is told and what the
// machine is made of are read from there, whatever happens to the ClusterPolicy in between.
func (c *choice) write(s *v1alpha1.RunStatus) {
	_, digest, _ := strings.Cut(c.image.Reference, "@")
	s.Level, s.RuntimeClass = c.level, c.runtimeClass
	s.Image = &v1alpha1.OfferedImage{Name: c.image.Name, Digest: digest, Reference: c.image.Reference, Architectures: c.image.Architectures}
}

var errNoPolicy = refuse("not_offered", "This cluster has no ClusterPolicy named %q, so no run starts here.", v1alpha1.ClusterPolicyName)

// policy gives the one ClusterPolicy, or nil when there is none.
func (r *Runs) policy(ctx context.Context) (*v1alpha1.ClusterPolicy, error) {
	out := &v1alpha1.ClusterPolicy{}
	err := r.Client.Get(ctx, client.ObjectKey{Name: v1alpha1.ClusterPolicyName}, out)
	if apierrors.IsNotFound(err) {
		return nil, nil
	}
	return out, err
}

// choose finds the level and the image of a run. Nothing falls back: what the place lacks is refused.
func (r *Runs) choose(ctx context.Context, run *v1alpha1.Run) (*choice, error) {
	policy, err := r.policy(ctx)
	if err != nil {
		return nil, err
	}
	if policy == nil {
		return nil, errNoPolicy
	}
	out := &choice{level: run.Spec.Level}
	if out.level == "" {
		out.level = v1alpha1.LevelVM
	}
	i := slices.IndexFunc(policy.Spec.Levels, func(l v1alpha1.OfferedLevel) bool { return l.Name == out.level })
	if i < 0 {
		return nil, refuse("not_offered", "The ClusterPolicy does not allow the level %q.", out.level)
	}
	out.runtimeClass = policy.Spec.Levels[i].RuntimeClass
	there, err := r.runtimeClassThere(ctx, out.runtimeClass)
	if err != nil {
		return nil, err
	}
	if !there {
		return nil, refuse("not_offered", "The level %q needs the RuntimeClass %q, which this cluster does not have.", out.level, out.runtimeClass)
	}

	program := v1alpha1.ProgramName(run.Spec.Program.Agent)
	if run.Spec.Program.Kind == "command" {
		program = "command"
	}
	i = slices.IndexFunc(policy.Spec.Images, func(o v1alpha1.ImageOffer) bool {
		if run.Spec.Image != "" {
			return o.Name == run.Spec.Image
		}
		return slices.Contains(o.For, program)
	})
	switch {
	case i >= 0:
		out.image = policy.Spec.Images[i]
	case run.Spec.Image != "":
		return nil, refuse("not_offered", "This place has no image named %q.", run.Spec.Image)
	default:
		return nil, refuse("not_offered", "This place has no image for %q.", program)
	}
	// The level vm takes a node that passed the check. Nothing is made before that is sure.
	if out.level == v1alpha1.LevelVM {
		if _, err := r.passed(ctx, policy, out.runtimeClass, out.image); err != nil {
			return nil, err
		}
	}
	return out, nil
}

func (r *Runs) runtimeClassThere(ctx context.Context, name string) (bool, error) {
	if name == "" {
		return true, nil
	}
	err := r.Live.Get(ctx, client.ObjectKey{Name: name}, &nodev1.RuntimeClass{})
	if apierrors.IsNotFound(err) {
		return false, nil
	}
	return err == nil, err
}
