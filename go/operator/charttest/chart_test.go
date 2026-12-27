// Package charttest reads what the chart renders: the rights, the rules of the cluster and the pods.
package charttest

import (
	"bytes"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"

	admissionv1 "k8s.io/api/admissionregistration/v1"

	"github.com/iRavenIO/aviary/go/kinds"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/internal/rendered"
)

func TestRights(t *testing.T) {
	list := rendered.Chart(t)
	cluster := rendered.All[rbacv1.ClusterRole](t, list, "ClusterRole")
	if len(cluster) != 1 || cluster["aviary"] == nil {
		t.Fatalf("there is one ClusterRole, aviary: %v", cluster)
	}
	bindings := rendered.All[rbacv1.ClusterRoleBinding](t, list, "ClusterRoleBinding")
	if len(bindings) != 1 || len(bindings["aviary"].Subjects) != 1 || bindings["aviary"].Subjects[0].Name != "aviary-operator" {
		t.Fatalf("only the operator has the ClusterRole: %v", bindings)
	}
	rules := map[string][]rbacv1.PolicyRule{"ClusterRole aviary": cluster["aviary"].Rules}
	for name, r := range rendered.All[rbacv1.Role](t, list, "Role") {
		if r.Namespace != "aviary-system" {
			t.Errorf("Role %s is in %s", name, r.Namespace)
		}
		rules["Role "+name] = r.Rules
	}
	for name, list := range rules {
		for _, r := range list {
			for _, words := range [][]string{r.APIGroups, r.Resources, r.Verbs} {
				if slices.ContainsFunc(words, func(w string) bool { return strings.Contains(w, "*") }) {
					t.Errorf("%s has a wildcard: %v", name, r)
				}
			}
			if len(r.NonResourceURLs) > 0 {
				t.Errorf("%s has addresses: %v", name, r)
			}
			for _, verb := range r.Verbs {
				if slices.Contains([]string{"escalate", "bind", "impersonate", "deletecollection", "proxy"}, verb) {
					t.Errorf("%s has the verb %s", name, verb)
				}
			}
			for _, resource := range r.Resources {
				switch base, sub, _ := strings.Cut(resource, "/"); {
				case base == "secrets" && !slices.Equal(r.Verbs, []string{"create"}):
					t.Errorf("%s reads or changes Secrets: %v", name, r)
				case sub != "" && sub != "status" && !(name == "Role aviary-client" && slices.Equal(r.ResourceNames, []string{"relay:session"})):
					t.Errorf("%s has %s", name, resource)
				case base == "serviceaccounts" || strings.HasPrefix(base, "role") || strings.HasPrefix(base, "clusterrole"),
					strings.Contains(base, "admission") && !(slices.Equal(r.Verbs, []string{"get"}) && slices.Equal(r.ResourceNames, []string{"aviary-runs"})), base == "customresourcedefinitions":
					t.Errorf("%s has %s", name, resource)
				}
			}
			if name == "ClusterRole aviary" && slices.Contains(r.Resources, "configmaps") && !slices.Equal(r.Verbs, []string{"create", "patch"}) {
				t.Errorf("the operator reads every ConfigMap: %v", r)
			}
		}
	}
}

// TestRuleCoversTheRights holds the policy aviary-operator against the ClusterRole: whatever the operator
// may write in a namespace has to be in the policy that holds it.
func TestRuleCoversTheRights(t *testing.T) {
	list := rendered.Chart(t)
	policies := rendered.All[admissionv1.ValidatingAdmissionPolicy](t, list, "ValidatingAdmissionPolicy")
	covered := func(policy, group, resource string) bool {
		return slices.ContainsFunc(policies[policy].Spec.MatchConstraints.ResourceRules, func(r admissionv1.NamedRuleWithOperations) bool {
			return slices.Contains(r.APIGroups, group) && slices.Contains(r.Resources, resource) && slices.Contains(r.APIVersions, "*") &&
				slices.Contains(r.Operations, admissionv1.Create) && slices.Contains(r.Operations, admissionv1.Update)
		})
	}
	roles := append(slices.Clone(rendered.All[rbacv1.ClusterRole](t, list, "ClusterRole")["aviary"].Rules),
		rendered.All[rbacv1.Role](t, list, "Role")["aviary-operator"].Rules...)
	for _, r := range roles {
		writes := slices.ContainsFunc(r.Verbs, func(v string) bool { return !slices.Contains([]string{"get", "list", "watch"}, v) })
		for _, group := range r.APIGroups {
			for _, resource := range r.Resources {
				if !writes || group == "aviary.iraven.io" {
					continue // our own kinds have their own policy
				}
				policy := "aviary-operator"
				if resource == "namespaces" {
					policy = "aviary-namespaces"
				}
				if !covered(policy, group, resource) {
					t.Errorf("the operator may write %s of %q, and %s does not hold it there", resource, group, policy)
				}
			}
		}
	}
	bindings := rendered.All[admissionv1.ValidatingAdmissionPolicyBinding](t, list, "ValidatingAdmissionPolicyBinding")
	if len(policies) != 3 || len(bindings) != 3 {
		t.Fatalf("three policies with a binding each: %v %v", policies, bindings)
	}
	for name, p := range policies {
		if *p.Spec.FailurePolicy != admissionv1.Fail {
			t.Errorf("%s does not fail closed", name)
		}
		if b := bindings[name]; b == nil || b.Spec.PolicyName != name || b.Spec.MatchResources != nil ||
			!slices.Equal(b.Spec.ValidationActions, []admissionv1.ValidationAction{admissionv1.Deny}) {
			t.Errorf("%s is not bound to refuse everywhere", name)
		}
		// What cannot be decided is refused. So a policy without a condition may only match our own kinds.
		for _, r := range p.Spec.MatchConstraints.ResourceRules {
			if len(p.Spec.MatchConditions) == 0 && !slices.Equal(r.APIGroups, []string{"aviary.iraven.io"}) {
				t.Errorf("%s matches things of others: %v", name, r)
			}
		}
	}
}

// TestNoOtherWayToAPod: the policy aviary-operator looks at pods. A right on a kind that makes pods by itself
// would go around it, since those pods come from another account.
func TestNoOtherWayToAPod(t *testing.T) {
	list := rendered.Chart(t)
	for _, r := range slices.Concat(rendered.All[rbacv1.ClusterRole](t, list, "ClusterRole")["aviary"].Rules,
		rendered.All[rbacv1.Role](t, list, "Role")["aviary-operator"].Rules) {
		for _, group := range r.APIGroups {
			if slices.Contains([]string{"apps", "batch"}, group) || slices.Contains(r.Resources, "replicationcontrollers") || slices.Contains(r.Resources, "podtemplates") {
				t.Errorf("the operator makes pods through %v of %q", r.Resources, group)
			}
		}
	}
}

// TestTheRuleOutlivesTheChart: the kinds stay after `helm uninstall`, so the rule on them stays too.
func TestTheRuleOutlivesTheChart(t *testing.T) {
	list := rendered.Chart(t)
	for _, u := range list {
		if strings.HasPrefix(u.GetKind(), "ValidatingAdmissionPolicy") {
			if kept := u.GetAnnotations()["helm.sh/resource-policy"] == "keep"; kept != (u.GetName() == "aviary-runs") {
				t.Errorf("%s %s: kept %v", u.GetKind(), u.GetName(), kept)
			}
		}
	}
}

func TestWhoReachesTheRelay(t *testing.T) {
	for _, in := range rendered.All[networkingv1.NetworkPolicy](t, rendered.Chart(t), "NetworkPolicy")["relay"].Spec.Ingress {
		if len(in.From) != 1 || in.From[0].IPBlock == nil || in.From[0].IPBlock.CIDR != "192.0.2.10/32" {
			t.Errorf("%+v", in.From)
		}
	}
}

// TestRightsOfTheCore are those that go/core/cluster names, and no more.
func TestRightsOfTheCore(t *testing.T) {
	var got []string
	for _, r := range rendered.All[rbacv1.Role](t, rendered.Chart(t), "Role")["aviary-core"].Rules {
		got = append(got, strings.Join(r.Resources, ",")+" "+strings.Join(r.ResourceNames, ",")+": "+strings.Join(r.Verbs, " "))
	}
	if want := []string{"configmaps : get list create", "configmaps core-keys: update", "runaccesses : get list"}; !slices.Equal(got, want) {
		t.Errorf("%q", got)
	}
}

func TestPodsOfTheSystem(t *testing.T) {
	list := rendered.Chart(t)
	pods := map[string]corev1.PodSpec{}
	for name, d := range rendered.All[appsv1.Deployment](t, list, "Deployment") {
		pods[name] = d.Spec.Template.Spec
	}
	for name, j := range rendered.All[batchv1.Job](t, list, "Job") {
		pods[name] = j.Spec.Template.Spec
	}
	if len(pods) != 5 {
		t.Fatalf("operator, core, relay, listener and check: %v", pods)
	}
	for name, p := range pods {
		token := p.AutomountServiceAccountToken != nil && !*p.AutomountServiceAccountToken
		if token == (name == "aviary-operator" || name == "aviary-core") {
			t.Errorf("only the operator and the core have a token of the API server: %s", name)
		}
		if p.HostNetwork || p.HostPID || p.HostIPC || p.SecurityContext == nil || !*p.SecurityContext.RunAsNonRoot {
			t.Errorf("%s is not closed in", name)
		}
		for _, v := range p.Volumes {
			if name == "aviary-core" {
				continue // TestThePodOfTheCore
			}
			t.Errorf("%s mounts %s", name, v.Name)
		}
		for _, c := range p.Containers {
			s := c.SecurityContext
			if s == nil || !*s.ReadOnlyRootFilesystem || *s.AllowPrivilegeEscalation || !slices.Equal(s.Capabilities.Drop, []corev1.Capability{"ALL"}) || len(s.Capabilities.Add) > 0 {
				t.Errorf("%s/%s is not closed in", name, c.Name)
			}
			if !strings.Contains(c.Image, "@sha256:") {
				t.Errorf("%s has no digest", name)
			}
		}
	}
}

// TestThePodOfTheCore: one at a time, with its volume and its three keys and nothing else.
func TestThePodOfTheCore(t *testing.T) {
	list := rendered.Chart(t)
	d := rendered.All[appsv1.Deployment](t, list, "Deployment")["aviary-core"]
	if d == nil || *d.Spec.Replicas != 1 || d.Spec.Strategy.Type != appsv1.RecreateDeploymentStrategyType {
		t.Fatalf("two cores could be on one volume: %+v", d)
	}
	p := d.Spec.Template.Spec
	if len(p.Containers) != 1 || len(p.InitContainers) > 0 || p.ServiceAccountName != "aviary-core" || *p.SecurityContext.RunAsUser == 0 || *p.SecurityContext.FSGroup == 0 {
		t.Errorf("%+v", p)
	}
	c := p.Containers[0]
	if !slices.Equal(c.Args, []string{"--system-namespace=aviary-system", "--result-days=30"}) {
		t.Errorf("%v", c.Args)
	}
	ports := map[string]int32{}
	for _, one := range c.Ports {
		ports[one.Name] = one.ContainerPort
	}
	if !maps.Equal(ports, map[string]int32{"records": 8445, "calls": 8443, "health": 8081}) || c.ReadinessProbe.HTTPGet.Path != "/readyz" {
		t.Errorf("%v %+v", ports, c.ReadinessProbe)
	}
	if len(p.Volumes) != 2 || p.Volumes[0].PersistentVolumeClaim == nil || p.Volumes[1].Secret == nil {
		t.Fatalf("%+v", p.Volumes)
	}
	keys := p.Volumes[1].Secret
	if *keys.DefaultMode&0o7 != 0 || len(keys.Items) != 3 || !c.VolumeMounts[1].ReadOnly || c.VolumeMounts[1].MountPath != "/etc/aviary/keys" || c.VolumeMounts[0].MountPath != "/var/lib/aviary" {
		t.Errorf("%+v %+v", keys, c.VolumeMounts)
	}
	claim := rendered.All[corev1.PersistentVolumeClaim](t, list, "PersistentVolumeClaim")[p.Volumes[0].PersistentVolumeClaim.ClaimName]
	if claim == nil || claim.Annotations["helm.sh/resource-policy"] != "keep" {
		t.Errorf("the log of all runs goes with the chart: %+v", claim)
	}
	for _, name := range []string{"Service", "NetworkPolicy"} { // both choose the pod by this label
		if d.Spec.Template.Labels["aviary.iraven.io/part"] != "core" {
			t.Errorf("the %s does not find the core", name)
		}
	}
}

func TestNetworkOfTheSystem(t *testing.T) {
	rules := rendered.All[networkingv1.NetworkPolicy](t, rendered.Chart(t), "NetworkPolicy")
	if c := rules["closed"]; c == nil || len(c.Spec.PodSelector.MatchLabels) > 0 || len(c.Spec.PolicyTypes) != 2 || len(c.Spec.Ingress)+len(c.Spec.Egress) > 0 {
		t.Error("the namespace is not closed by default")
	}
	for name, r := range rules {
		if name != "closed" && len(r.Spec.PodSelector.MatchLabels) == 0 {
			t.Errorf("%s opens something for every pod", name)
		}
		for _, e := range r.Spec.Egress {
			if len(e.To) == 0 || len(e.Ports) == 0 {
				t.Errorf("%s opens the way to everywhere", name)
			}
		}
	}
	// The API server, and one port each of what no machine may reach.
	var ways []string
	for _, e := range rules["operator"].Spec.Egress {
		for _, to := range e.To {
			where := ""
			switch {
			case to.IPBlock != nil && len(to.IPBlock.Except) == 0:
				where = to.IPBlock.CIDR
			case to.PodSelector != nil && to.NamespaceSelector == nil && len(to.PodSelector.MatchLabels) == 1:
				where = to.PodSelector.MatchLabels["aviary.iraven.io/part"]
			}
			for _, p := range e.Ports {
				ways = append(ways, fmt.Sprintf("%s %s", where, p.Port))
			}
		}
	}
	if want := []string{"192.0.2.10/32 443", "192.0.2.10/32 6443", "10.42.0.0/16 10250", "10.43.0.0/16 10250", "core 8445", "198.51.100.7/32 443"}; !slices.Equal(ways, want) {
		t.Errorf("the operator reaches %q", ways)
	}
	reached := func(core *networkingv1.NetworkPolicy) (in []string) {
		for _, i := range core.Spec.Ingress {
			if len(i.From) == 0 || len(i.Ports) != 1 {
				t.Error("the core is open to everybody, or at more than one port")
			}
			for _, from := range i.From {
				if from.IPBlock != nil {
					in = append(in, fmt.Sprintf("%s %s", from.IPBlock.CIDR, i.Ports[0].Port))
					continue
				}
				in = append(in, fmt.Sprintf("%s %s %v", from.PodSelector.MatchLabels["aviary.iraven.io/part"], i.Ports[0].Port, from.NamespaceSelector != nil))
			}
		}
		return in
	}
	if want := []string{"relay 8443 false", "keeper 8445 true", "operator 8445 false"}; !slices.Equal(reached(rules["core"]), want) {
		t.Errorf("the core is reached by %q", reached(rules["core"]))
	}
	// The core goes to port 8443 of a keeper in a namespace of a run, and no other rule of the chart opens that port
	// toward a keeper.
	var toKeepers []string
	for name, rule := range rules {
		for _, e := range rule.Spec.Egress {
			for _, to := range e.To {
				if to.PodSelector == nil || to.PodSelector.MatchLabels["aviary.iraven.io/part"] != "keeper" {
					continue
				}
				managed := to.NamespaceSelector != nil && to.NamespaceSelector.MatchLabels["aviary.iraven.io/managed"] == "true"
				for _, p := range e.Ports {
					toKeepers = append(toKeepers, fmt.Sprintf("%s %s %v", name, p.Port, managed))
				}
			}
		}
	}
	if want := []string{"core 8443 true"}; !slices.Equal(toKeepers, want) {
		t.Errorf("the keepers are reached by %q", toKeepers)
	}
	out, errs, err := rendered.Helm(t, "aviary-system", append(slices.Clone(rendered.Needed), "core.clientRanges={198.51.100.0/24}"))
	if err != nil {
		t.Fatal(errs)
	}
	named := rendered.All[networkingv1.NetworkPolicy](t, rendered.Objects(t, out), "NetworkPolicy")["core"]
	if want := []string{"relay 8443 false", "198.51.100.0/24 8443", "keeper 8445 true", "operator 8445 false"}; !slices.Equal(reached(named), want) {
		t.Errorf("with named clients the core is reached by %q", reached(named))
	}
	service := rendered.All[corev1.Service](t, rendered.Chart(t), "Service")["core"]
	if p := service.Spec.Ports; service.Spec.Type != "" || len(p) != 2 || p[0].Port != 8443 || p[1].Port != 8445 || service.Spec.Selector["aviary.iraven.io/part"] != "core" {
		t.Errorf("the service of the core: %+v", service.Spec)
	}
}

func TestChartRefuses(t *testing.T) {
	without := func(name string) []string {
		return slices.DeleteFunc(slices.Clone(rendered.Needed), func(s string) bool { return strings.HasPrefix(s, name+"=") })
	}
	for name, c := range map[string]struct {
		namespace string
		set       []string
		says      string
	}{
		"other namespace":  {"default", rendered.Needed, "aviary-system"},
		"no image":         {"aviary-system", without("image"), "digest"},
		"a tag":            {"aviary-system", append(without("keeperImage"), "keeperImage=example.com/a:latest"), "digest"},
		"no ranges":        {"aviary-system", without("network.clusterRanges"), "clusterRanges"},
		"no API server":    {"aviary-system", without("network.apiServer.ranges"), "apiServer"},
		"no clients":       {"aviary-system", without("relay.clientRanges"), "clientRanges"},
		"all at the core":  {"aviary-system", append(slices.Clone(rendered.Needed), "core.clientRanges={0.0.0.0/0}"), "core.clientRanges"},
		"no outside":       {"aviary-system", without("clusterPolicy.outsideTarget"), "outsideTarget"},
		"outside by name":  {"aviary-system", append(without("clusterPolicy.outsideTarget"), "clusterPolicy.outsideTarget=example.com:443"), "outsideTarget"},
		"outside, no port": {"aviary-system", append(without("clusterPolicy.outsideTarget"), "clusterPolicy.outsideTarget=198.51.100.7"), "outsideTarget"},
		"no levels":        {"aviary-system", append(rendered.Needed[:len(rendered.Needed):len(rendered.Needed)], "clusterPolicy.levels=null"), "clusterPolicy.levels"},
		"no runs":          {"aviary-system", append(slices.Clone(rendered.Needed), "maxRuns=0"), "maxRuns"},
	} {
		if _, errs, err := rendered.Helm(t, c.namespace, c.set); err == nil || !strings.Contains(errs, c.says) {
			t.Errorf("%s: wanted a refusal with %q, got %v %s", name, c.says, err, errs)
		}
	}
}

func TestSameKindsAsTheModule(t *testing.T) {
	made, err := kinds.CRDs.ReadDir("crd")
	if err != nil {
		t.Fatal(err)
	}
	here, _ := filepath.Glob(rendered.Dir() + "/files/crds/*.yaml")
	if len(here) != len(made) {
		t.Errorf("the chart has %d definitions, the module %d", len(here), len(made))
	}
	for _, f := range made {
		want, _ := kinds.CRDs.ReadFile("crd/" + f.Name())
		got, err := os.ReadFile(rendered.Dir() + "/files/crds/" + f.Name())
		if err != nil || !bytes.Equal(want, got) {
			t.Errorf("chart/files/crds/%s differs from go/kinds/crd; copy it", f.Name())
		}
	}
}

// TestTheClusterPolicy: the address of the internet stands in one place, and the operator's rule follows it.
func TestTheClusterPolicy(t *testing.T) {
	for address, cidr := range map[string]string{"203.0.113.7:8443": "203.0.113.7/32", "[2001:db8::7]:8443": "2001:db8::7/128"} {
		out, errs, err := rendered.Helm(t, "aviary-system", append(rendered.Needed[:len(rendered.Needed):len(rendered.Needed)], "clusterPolicy.outsideTarget="+address))
		if err != nil {
			t.Fatalf("%v %s", err, errs)
		}
		list := rendered.Objects(t, out)
		p := rendered.All[v1alpha1.ClusterPolicy](t, list, "ClusterPolicy")[v1alpha1.ClusterPolicyName]
		if p == nil || p.Spec.OutsideTarget != address || len(p.Spec.Levels) != 1 || len(p.Spec.Images) != 1 {
			t.Fatalf("%+v", p)
		}
		egress := rendered.All[networkingv1.NetworkPolicy](t, list, "NetworkPolicy")["operator"].Spec.Egress
		last := egress[len(egress)-1]
		if len(last.To) != 1 || last.To[0].IPBlock == nil || last.To[0].IPBlock.CIDR != cidr || len(last.Ports) != 1 || last.Ports[0].Port.IntValue() != 8443 {
			t.Errorf("for %s the operator reaches %+v", address, last)
		}
		// The first install makes the kind and an object of it, so the object has to come last.
		if p.Annotations["helm.sh/hook"] == "" || p.Annotations["meta.helm.sh/release-name"] != "aviary" || p.Annotations["meta.helm.sh/release-namespace"] != "aviary-system" {
			t.Errorf("%v", p.Annotations)
		}
	}
	// Where the cluster knows the kind, an upgrade must not remove the object and make it again.
	out, errs, err := rendered.Helm(t, "aviary-system", rendered.Needed, "--api-versions", "aviary.iraven.io/v1alpha1/ClusterPolicy")
	if err != nil {
		t.Fatalf("%v %s", err, errs)
	}
	p := rendered.All[v1alpha1.ClusterPolicy](t, rendered.Objects(t, out), "ClusterPolicy")[v1alpha1.ClusterPolicyName]
	if p == nil || p.Annotations["helm.sh/hook"] != "" || p.Annotations["meta.helm.sh/release-name"] != "aviary" || p.Labels["app.kubernetes.io/managed-by"] != "Helm" {
		t.Errorf("%+v", p)
	}
}

// TestNoKeysWithoutTheWord: runs may not name Secrets unless somebody writes `allow`.
func TestNoKeysWithoutTheWord(t *testing.T) {
	for word, want := range map[string]v1alpha1.SecretsMode{"": v1alpha1.SecretsRefuse, "allow": v1alpha1.SecretsAllow} {
		set := rendered.Needed[:len(rendered.Needed):len(rendered.Needed)]
		if word != "" {
			set = append(set, "clusterPolicy.secrets="+word)
		}
		out, errs, err := rendered.Helm(t, "aviary-system", set)
		if err != nil {
			t.Fatalf("%v %s", err, errs)
		}
		p := rendered.All[v1alpha1.ClusterPolicy](t, rendered.Objects(t, out), "ClusterPolicy")[v1alpha1.ClusterPolicyName]
		if p == nil || p.Spec.Secrets != want {
			t.Errorf("with %q: %+v", word, p)
		}
	}
}

// TestTheRelayHasNoRight: it passes bytes. So it writes neither a Run nor what the core reads about one, and what the core
// signs about a run is not the relay's word.
func TestTheRelayHasNoRight(t *testing.T) {
	list := rendered.Chart(t)
	if a := rendered.All[corev1.ServiceAccount](t, list, "ServiceAccount")["aviary-relay"]; a == nil || a.AutomountServiceAccountToken == nil || *a.AutomountServiceAccountToken {
		t.Errorf("%+v", a)
	}
	if pod := rendered.All[appsv1.Deployment](t, list, "Deployment")["aviary-relay"].Spec.Template.Spec; pod.ServiceAccountName != "aviary-relay" {
		t.Errorf("the relay is %q", pod.ServiceAccountName)
	}
	var subjects []rbacv1.Subject
	for _, b := range rendered.All[rbacv1.RoleBinding](t, list, "RoleBinding") {
		subjects = append(subjects, b.Subjects...)
	}
	for _, b := range rendered.All[rbacv1.ClusterRoleBinding](t, list, "ClusterRoleBinding") {
		subjects = append(subjects, b.Subjects...)
	}
	for _, s := range subjects {
		if s.Name == "aviary-relay" || s.Kind == "Group" && strings.HasPrefix(s.Name, "system:") {
			t.Errorf("the relay has a right by %+v", s)
		}
	}
}

// The operator alone reads the login for the images of a run, and only when a Secret is named.
func TestTheLoginOfARegistry(t *testing.T) {
	out, errs, err := rendered.Helm(t, "aviary-system", append(slices.Clone(rendered.Needed), "runPullSecret=pull-only"))
	if err != nil {
		t.Fatal(err, errs)
	}
	if n := strings.Count(string(out), "pull-only"); n != 1 {
		t.Errorf("the Secret is named %d times", n)
	}
	if !strings.Contains(string(out), "--pull-login-file=/etc/aviary/registry/login.json") {
		t.Error("the operator is not told of the login")
	}
}
