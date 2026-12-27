// Package admitted evaluates the rules of the chart with the code of the API server itself, its limits on
// cost included.
package admitted

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	admissionv1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apiserver/pkg/admission"
	"k8s.io/apiserver/pkg/admission/plugin/policy/validating"
	"k8s.io/apiserver/pkg/authentication/user"
	"k8s.io/apiserver/pkg/authorization/authorizer"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/informers"
	"k8s.io/client-go/kubernetes/fake"
	"k8s.io/client-go/kubernetes/scheme"
	"sigs.k8s.io/yaml"

	"github.com/iRavenIO/aviary/go/operator/internal/rendered"
)

// Operator is the account of the operator.
const Operator = "system:serviceaccount:aviary-system:aviary-operator"

// RunNamespace is a namespace with the label of a run.
var RunNamespace = "aviary-run-" + strings.Repeat("0a", 16)

// Rights answers `<user> <verb> <resource> <namespace>/<name>`.
type Rights map[string]bool

func (r Rights) Authorize(_ context.Context, a authorizer.Attributes) (authorizer.Decision, string, error) {
	if r[fmt.Sprintf("%s %s %s %s/%s", a.GetUser().GetName(), a.GetVerb(), a.GetResource(), a.GetNamespace(), a.GetName())] {
		return authorizer.DecisionAllow, "", nil
	}
	return authorizer.DecisionNoOpinion, "", nil
}

// Server is the admission part of an API server with the policies of the chart. The code that matches,
// evaluates and counts the cost is the API server's own.
func Server(t *testing.T, r Rights) *validating.Plugin {
	t.Helper()
	namespace := func(name string, labels map[string]string) *corev1.Namespace {
		return &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name, Labels: labels}}
	}
	managed := map[string]string{"aviary.iraven.io/managed": "true"}
	objects := []runtime.Object{
		namespace("team", nil), namespace("aviary-system", nil), namespace(RunNamespace, managed),
		namespace("labelled", managed), namespace("aviary-run-"+strings.Repeat("1", 32), nil),
	}
	list := rendered.Chart(t)
	for _, p := range rendered.All[admissionv1.ValidatingAdmissionPolicy](t, list, "ValidatingAdmissionPolicy") {
		// What an API server fills in when it stores a policy.
		p.Spec.MatchConstraints.NamespaceSelector = &metav1.LabelSelector{}
		p.Spec.MatchConstraints.ObjectSelector = &metav1.LabelSelector{}
		objects = append(objects, p)
	}
	for _, b := range rendered.All[admissionv1.ValidatingAdmissionPolicyBinding](t, list, "ValidatingAdmissionPolicyBinding") {
		objects = append(objects, b)
	}
	client := fake.NewClientset(objects...)
	factory := informers.NewSharedInformerFactory(client, 0)
	plugin, err := validating.NewPlugin(nil)
	if err != nil {
		t.Fatal(err)
	}
	ctx, stop := context.WithCancel(context.Background())
	t.Cleanup(stop)
	plugin.SetExternalKubeClientSet(client)
	plugin.SetExternalKubeInformerFactory(factory)
	plugin.SetDynamicClient(dynamicfake.NewSimpleDynamicClient(scheme.Scheme))
	plugin.SetRESTMapper(meta.NewDefaultRESTMapper(nil))
	plugin.SetUnconditionalAuthorizer(r)
	plugin.SetDrainedNotification(ctx.Done())
	plugin.SetEnabled(true)
	if err := plugin.ValidateInitialization(); err != nil {
		t.Fatal(err)
	}
	factory.Start(ctx.Done())
	factory.WaitForCacheSync(ctx.Done())
	return plugin
}

// Request is one write as an API server sees it. An UPDATE has Old before it, or the same object.
type Request struct {
	User, Op, Resource, Sub, Namespace, Name, Object string
	Old                                              string
}

var kindOf = map[string]schema.GroupVersionKind{
	"runs":            {Group: "aviary.iraven.io", Version: "v1alpha1", Kind: "Run"},
	"runaccesses":     {Group: "aviary.iraven.io", Version: "v1alpha1", Kind: "RunAccess"},
	"clusterpolicies": {Group: "aviary.iraven.io", Version: "v1alpha1", Kind: "ClusterPolicy"},
	"pods":            {Version: "v1", Kind: "Pod"},
	"secrets":         {Version: "v1", Kind: "Secret"},
	"configmaps":      {Version: "v1", Kind: "ConfigMap"},
	"namespaces":      {Version: "v1", Kind: "Namespace"},
	"leases":          {Group: "coordination.k8s.io", Version: "v1", Kind: "Lease"},
	"networkpolicies": {Group: "networking.k8s.io", Version: "v1", Kind: "NetworkPolicy"},
	"services":        {Version: "v1", Kind: "Service"},
}

// Send gives the refusal, or nil.
func (r Request) Send(t *testing.T, plugin *validating.Plugin) error {
	t.Helper()
	gvk := kindOf[r.Resource]
	obj := &unstructured.Unstructured{Object: map[string]any{}}
	if err := yaml.Unmarshal([]byte(r.Object), &obj.Object); err != nil {
		t.Fatal(err)
	}
	if obj.Object == nil {
		obj.Object = map[string]any{}
	}
	obj.SetGroupVersionKind(gvk)
	obj.SetName(r.Name)
	obj.SetNamespace(r.Namespace)
	var now, old runtime.Object = obj, nil
	switch r.Op {
	case "UPDATE":
		before := obj.DeepCopy()
		if r.Old != "" {
			before.Object = map[string]any{}
			if err := yaml.Unmarshal([]byte(r.Old), &before.Object); err != nil {
				t.Fatal(err)
			}
			before.SetGroupVersionKind(gvk)
			before.SetName(r.Name)
			before.SetNamespace(r.Namespace)
		}
		old = before
	case "DELETE":
		now, old = nil, obj
	}
	attr := admission.NewAttributesRecord(now, old, gvk, r.Namespace, r.Name, gvk.GroupVersion().WithResource(r.Resource), r.Sub,
		admission.Operation(r.Op), nil, false, &user.DefaultInfo{Name: r.User})
	ctx, stop := context.WithTimeout(context.Background(), 30*time.Second)
	defer stop()
	return plugin.Validate(ctx, attr, admission.NewObjectInterfacesFromScheme(scheme.Scheme))
}
