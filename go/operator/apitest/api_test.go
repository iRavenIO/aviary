//go:build envtest

// Package apitest holds the kinds, the rules and the rights of the chart against a real API server.
package apitest

import (
	"context"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/internal/rendered"
	"github.com/iRavenIO/aviary/go/operator/runs"
	authorizationv1 "k8s.io/api/authorization/v1"
	corev1 "k8s.io/api/core/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/rest"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	"sigs.k8s.io/yaml"
)

const (
	system    = "aviary-system"
	operator  = "system:serviceaccount:" + system + ":aviary-operator"
	coreName  = "system:serviceaccount:" + system + ":aviary-core"
	relayName = "system:serviceaccount:" + system + ":aviary-relay"
)

var ctx = context.Background()

type server struct {
	t     *testing.T
	admin *rest.Config
	root  client.Client
}

func (s *server) as(user string) client.Client {
	s.t.Helper()
	cfg := rest.CopyConfig(s.admin)
	if user != "" {
		cfg.Impersonate = rest.ImpersonationConfig{UserName: user, Groups: []string{"system:authenticated"}}
	}
	scheme, err := runs.Scheme()
	if err != nil {
		s.t.Fatal(err)
	}
	c, err := client.New(cfg, client.Options{Scheme: scheme})
	if err != nil {
		s.t.Fatal(err)
	}
	return c
}

func (s *server) make(o client.Object) {
	s.t.Helper()
	if err := s.root.Create(ctx, o); err != nil {
		s.t.Fatalf("%T %s: %v", o, o.GetName(), err)
	}
}

// readmeRole is a Role of the chart's README, as it is written there.
func readmeRole(t *testing.T, name string) *rbacv1.Role {
	t.Helper()
	text, err := os.ReadFile("../../../chart/README.md")
	if err != nil {
		t.Fatal(err)
	}
	var found string
	for _, block := range regexp.MustCompile("(?s)```yaml\nkind: Role\n.*?\n```").FindAllString(string(text), -1) {
		if strings.Contains(block, "name: "+name+",") {
			found = block
		}
	}
	role := &rbacv1.Role{}
	if err := yaml.UnmarshalStrict([]byte(strings.Trim(strings.TrimPrefix(found, "```yaml"), "`\n")), role); err != nil || len(role.Rules) == 0 {
		t.Fatalf("the Role %s of the README: %v", name, err)
	}
	return role
}

func start(t *testing.T) *server {
	t.Helper()
	never := false // whatever USE_EXISTING_CLUSTER says: never the cluster of a kubeconfig
	env := &envtest.Environment{UseExistingCluster: &never, CRDDirectoryPaths: []string{"../../../chart/files/crds"}, ErrorIfCRDPathMissing: true}
	env.ControlPlane.GetAPIServer().Configure().Set("authorization-mode", "RBAC")
	admin, err := env.Start() // fails when the server does not take a kind, the cost of its rules included
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = env.Stop() })
	s := &server{t: t, admin: admin}
	s.root = s.as("")
	for _, name := range []string{system, "team"} {
		s.make(&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name}})
	}
	for _, u := range rendered.Chart(t) {
		switch u.GetKind() {
		case "CustomResourceDefinition", "ClusterPolicy", "Job", "Deployment":
			continue
		}
		s.make(u)
	}
	// alice and bob have the Role of the README for people; carol has its administrator role.
	role, admins := readmeRole(t, "aviary-runs"), readmeRole(t, "aviary-admins")
	s.make(role)
	s.make(admins)
	bind := func(name, role string, users ...string) {
		b := &rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: name}, RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: role}}
		for _, u := range users {
			b.Subjects = append(b.Subjects, rbacv1.Subject{Kind: "User", APIGroup: rbacv1.GroupName, Name: u})
		}
		s.make(b)
	}
	bind("people", role.Name, "alice", "bob")
	bind("admins", admins.Name, "carol")
	return s
}

func run(name, creator string, change ...func(*v1alpha1.Run)) *v1alpha1.Run {
	r := &v1alpha1.Run{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: name},
		Spec: v1alpha1.RunSpec{CreatedBy: creator, Interaction: "none", Life: "task", Level: v1alpha1.LevelContainer,
			Program: v1alpha1.Program{Kind: "command", Argv: []v1alpha1.Argument{"true"}}},
	}
	for _, f := range change {
		f(r)
	}
	return r
}

// refused wants an error that holds the text.
func refused(t *testing.T, what string, err error, text string) {
	t.Helper()
	if err == nil || !strings.Contains(err.Error(), text) {
		t.Errorf("%s: want a refusal with %q, got %v", what, text, err)
	}
}

func TestTheAPIServer(t *testing.T) {
	s := start(t)
	alice, bob, carol := s.as("alice"), s.as("bob"), s.as("carol")

	// A new rule takes a moment to hold.
	for i := 0; ; i++ {
		err := alice.Create(ctx, run("probe", "bob"), client.DryRunAll)
		if err != nil && strings.Contains(err.Error(), "not the name of the caller") {
			break
		}
		if i == 150 {
			t.Fatalf("the rule does not hold: %v", err)
		}
		time.Sleep(200 * time.Millisecond)
	}

	t.Run("who created it", func(t *testing.T) {
		refused(t, "a forged creator", bob.Create(ctx, run("forged", "alice")), "not the name of the caller")
		mine := run("mine", "alice")
		if err := alice.Create(ctx, mine); err != nil {
			t.Fatal(err)
		}
		// A patch, which the README's Role allows: a refusal then comes from the kind or the rule, not from the rights.
		patch := func(c client.Client, body string) error {
			return c.Patch(ctx, mine.DeepCopy(), client.RawPatch("application/merge-patch+json", []byte(body)))
		}
		refused(t, "another creator", patch(bob, `{"spec":{"createdBy":"bob"}}`), "the request of a run cannot be changed")
		refused(t, "another program by another person", patch(bob, `{"spec":{"program":{"argv":["false"]}}}`), "is invalid")
		refused(t, "another program by its creator", patch(alice, `{"spec":{"program":{"argv":["false"]}}}`), "is invalid")
		refused(t, "another life by another person", patch(bob, `{"spec":{"life":"session"}}`), "is invalid")
		status := mine.DeepCopy()
		status.Status.State = "running"
		refused(t, "a status by an administrator", s.root.Status().Update(ctx, status), "Only the operator of Aviary writes a status")
	})

	t.Run("limits of the files", func(t *testing.T) {
		files := func(change func(*v1alpha1.Files)) func(*v1alpha1.Run) {
			return func(r *v1alpha1.Run) {
				f := &v1alpha1.Files{Kind: "git", URL: "https://git.example.com/a.git"}
				change(f)
				r.Spec.Inputs = &v1alpha1.Inputs{Files: f}
			}
		}
		good := run("files", "alice", files(func(f *v1alpha1.Files) { f.Commit, f.Depth = strings.Repeat("a", 40), 1000 }))
		if err := alice.Create(ctx, good, client.DryRunAll); err != nil {
			t.Fatalf("a run with files within the limits: %v", err)
		}
		many := make([]string, 101)
		for i := range many {
			many[i] = "x"
		}
		for field, change := range map[string]func(*v1alpha1.Files){
			"commit":  func(f *v1alpha1.Files) { f.Commit = strings.Repeat("a", 39) },
			"depth":   func(f *v1alpha1.Files) { f.Depth = 1001 },
			"exclude": func(f *v1alpha1.Files) { f.Exclude = many },
		} {
			refused(t, field+" over its limit", alice.Create(ctx, run("over", "alice", files(change)), client.DryRunAll), field)
		}
	})

	t.Run("who takes a run back", func(t *testing.T) {
		stop := func(c client.Client, r *v1alpha1.Run) error {
			return c.Patch(ctx, r.DeepCopy(), client.RawPatch("application/merge-patch+json", []byte(`{"spec":{"stop":true}}`)))
		}
		first, second := run("first", "alice"), run("second", "alice")
		for _, r := range []*v1alpha1.Run{first, second} {
			if err := alice.Create(ctx, r); err != nil {
				t.Fatal(err)
			}
		}
		refused(t, "another person", stop(bob, first), "takes it back")
		if err := stop(alice, first); err != nil {
			t.Errorf("its creator: %v", err)
		}
		if err := stop(carol, second); err != nil {
			t.Errorf("the holder of the administrator role: %v", err)
		}
	})

	t.Run("rights", func(t *testing.T) {
		can := func(user, verb, group, resource, namespace string) bool {
			review := &authorizationv1.SubjectAccessReview{Spec: authorizationv1.SubjectAccessReviewSpec{User: user,
				ResourceAttributes: &authorizationv1.ResourceAttributes{Verb: verb, Group: group, Resource: resource, Namespace: namespace}}}
			if err := s.root.Create(ctx, review); err != nil {
				t.Fatal(err)
			}
			return review.Status.Allowed
		}
		const ours = "aviary.iraven.io"
		for _, c := range []struct {
			want                                   bool
			user, verb, group, resource, namespace string
		}{
			{true, operator, "list", ours, "runs", ""},
			{true, operator, "create", "", "pods", "aviary-run-x"},
			{false, operator, "get", "", "secrets", "team"},
			{false, operator, "list", "", "secrets", ""},
			{false, operator, "create", ours, "runs", "team"},
			{false, operator, "create", "rbac.authorization.k8s.io", "clusterrolebindings", ""},
			{true, coreName, "list", ours, "runaccesses", system},
			{true, coreName, "list", "", "configmaps", system},
			{false, coreName, "get", "", "secrets", system},
			{false, coreName, "list", ours, "runs", ""},
			{false, coreName, "create", "", "pods", system},
			{false, relayName, "get", "", "configmaps", system},
			{false, relayName, "list", ours, "runs", ""},
			{true, "alice", "create", ours, "runs", "team"},
			{true, "alice", "create", ours, "runaccesses", "team"},
			{false, "alice", "create", ours, "runs", system},
			{false, "alice", "stopothers", ours, "runs", "team"},
			{false, "alice", "get", "", "secrets", "team"},
			{false, "alice", "create", "", "pods", "team"},
			{false, "alice", "update", ours, "clusterpolicies", ""},
		} {
			if got := can(c.user, c.verb, c.group, c.resource, c.namespace); got != c.want {
				t.Errorf("%s %s %s in %q: %v", c.user, c.verb, c.resource, c.namespace, got)
			}
		}
	})
}
