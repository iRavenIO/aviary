package runs

import (
	"maps"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/internal/admitted"
	contract "github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// prepared is the status of a run whose image and level are chosen.
func prepared() v1alpha1.RunStatus {
	var out v1alpha1.RunStatus
	(&choice{level: v1alpha1.LevelVM, runtimeClass: "kata", image: usualPolicy().Spec.Images[0]}).write(&out)
	return out
}

func someKeeper() *corev1.Pod {
	return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Namespace: runNS, Annotations: map[string]string{agentSecretAnnotation: "agent-link-x"}}}
}

// TestTheRuleLetsOurPodsThrough holds the pods against the policy aviary-operator of the chart.
func TestTheRuleLetsOurPodsThrough(t *testing.T) {
	server := admitted.Server(t, admitted.Rights{})
	below := prepared()
	below.Level, below.RuntimeClass = v1alpha1.LevelContainer, ""
	for _, p := range []*corev1.Pod{
		keeperPod(Config{System: system, KeeperImage: keeperI}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, false),
		ProbePod(Config{System: system, KeeperImage: keeperI}, runNS, &corev1.Pod{Status: corev1.PodStatus{PodIP: "10.42.1.17"}}),
		AgentPod(Config{System: system}, someKeeper(), prepared(), usualPolicy().Spec, []string{"n1"}),
		AgentPod(Config{System: system}, someKeeper(), below, usualPolicy().Spec, nil),
	} {
		r := admitted.Request{User: admitted.Operator, Op: "CREATE", Resource: "pods", Namespace: admitted.RunNamespace, Name: p.Name, Object: asJSON(p)}
		if err := r.Send(t, server); err != nil {
			t.Errorf("%s: %v", p.Name, err)
		}
	}
}

// TestTheRuleGivesRootOnlyToAVM: the rights of root pass the policy of the chart only with the RuntimeClass of vm.
func TestTheRuleGivesRootOnlyToAVM(t *testing.T) {
	server := admitted.Server(t, admitted.Rights{})
	keeper := someKeeper()
	keeper.Annotations[rootAnnotation] = "true"
	for class, admit := range map[string]bool{"kata": true, "runc": false, "": false} {
		p := AgentPod(Config{System: system}, keeper, prepared(), usualPolicy().Spec, []string{"n1"})
		if p.Spec.RuntimeClassName = &class; class == "" {
			p.Spec.RuntimeClassName = nil
		}
		r := admitted.Request{User: admitted.Operator, Op: "CREATE", Resource: "pods", Namespace: admitted.RunNamespace, Name: p.Name, Object: asJSON(p)}
		if err := r.Send(t, server); (err == nil) != admit {
			t.Errorf("root with the class %q: %v", class, err)
		}
	}
}

func mounts(c corev1.Container) map[string]string {
	out := map[string]string{}
	for _, m := range c.VolumeMounts {
		out[m.Name] = m.MountPath
	}
	return out
}

func container(t *testing.T, p *corev1.Pod, name string) corev1.Container {
	t.Helper()
	i := slices.IndexFunc(p.Spec.Containers, func(c corev1.Container) bool { return c.Name == name })
	if i < 0 {
		t.Fatalf("no container %s", name)
	}
	return p.Spec.Containers[i]
}

func TestKeeperPod(t *testing.T) {
	p := keeperPod(Config{System: system, KeeperImage: keeperI}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, false)
	if len(p.Spec.Containers) != 4 || *p.Spec.AutomountServiceAccountToken || !*p.Spec.SecurityContext.RunAsNonRoot || p.Spec.RestartPolicy != corev1.RestartPolicyNever {
		t.Errorf("%+v", p.Spec)
	}
	users := map[int64]bool{}
	for _, c := range p.Spec.Containers {
		s := c.SecurityContext
		users[*s.RunAsUser] = true
		if !*s.ReadOnlyRootFilesystem || *s.AllowPrivilegeEscalation || len(s.Capabilities.Add) > 0 || !slices.Equal(s.Capabilities.Drop, []corev1.Capability{"ALL"}) {
			t.Errorf("%s is not closed in: %+v", c.Name, s)
		}
	}
	if len(users) != 4 {
		t.Error("two containers have one user")
	}
	// Each folder of a socket is in the two containers that speak over it and in no third. Secrets are in
	// the one container that needs them.
	want := map[string][]string{
		"keeper-netstack": {"keeper", "netstack"}, "keeper-proxy": {"keeper", "proxy"}, "keeper-injector": {"injector", "keeper"},
		"netstack-proxy": {"netstack", "proxy"}, "proxy-injector": {"injector", "proxy"},
		"run": {"keeper"}, "link": {"keeper"}, "data": {"keeper"},
	}
	got := map[string][]string{}
	for _, c := range p.Spec.Containers {
		for name := range mounts(c) {
			got[name] = append(got[name], c.Name)
		}
	}
	for _, v := range p.Spec.Volumes {
		slices.Sort(got[v.Name])
		if !slices.Equal(got[v.Name], want[v.Name]) {
			t.Errorf("%s is mounted in %v and not in %v", v.Name, got[v.Name], want[v.Name])
		}
	}
	if len(p.Spec.Volumes) != len(want) || len(got) != len(want) {
		t.Errorf("volumes: %v", got)
	}
}

func TestLinkKeysAreApart(t *testing.T) {
	c := usual(t)
	c.running()
	_, own := c.told()
	names := map[string][]string{}
	for _, p := range []string{"keeper", "agent", "probe"} {
		for _, v := range there[corev1.Pod](c, runNS, p).Spec.Volumes {
			if v.Secret != nil {
				names[p] = append(names[p], v.Secret.SecretName)
			}
		}
		if want := map[string]int{"keeper": 2}[p]; len(names[p]) != max(want, 1) {
			t.Fatalf("%s mounts %v", p, names[p])
		}
	}
	of := func(pod string) []string {
		return slices.Sorted(maps.Keys(there[corev1.Secret](c, runNS, names[pod][0]).Data))
	}
	if got := of("agent"); !slices.Equal(got, []string{"keeper-address", "keeper-pin", "tls.crt", "tls.key"}) {
		t.Errorf("the machine of the program holds %v", got)
	}
	if got := of("probe"); !slices.Equal(got, []string{"tls.crt", "tls.key"}) {
		t.Errorf("the probe holds %v", got)
	}
	if names["keeper"][0] == names["agent"][0] || names["probe"][0] == names["agent"][0] || names["keeper"][0] != own.Name {
		t.Errorf("two pods have one Secret: %v", names)
	}
	agent, probe := there[corev1.Secret](c, runNS, names["agent"][0]).Data, there[corev1.Secret](c, runNS, names["probe"][0]).Data
	keys := map[string]bool{string(own.Data["tls.key"]): true, string(agent["tls.key"]): true, string(probe["tls.key"]): true}
	if len(keys) != 3 {
		t.Error("two pods have one key")
	}
	if string(agent["keeper-pin"]) != pinOf(t, own.Data["tls.crt"], own.Data["tls.key"]) || string(agent["keeper-address"]) != "10.43.0.77:7443" {
		t.Errorf("the machine looks for its keeper at %s", agent["keeper-address"])
	}
}

func TestAgentPod(t *testing.T) {
	run, spec := prepared(), usualPolicy().Spec
	p := AgentPod(Config{System: system}, someKeeper(), run, spec, nil)
	a := container(t, p, "agent")
	if *p.Spec.AutomountServiceAccountToken || *p.Spec.EnableServiceLinks || p.Spec.HostNetwork || *p.Spec.RuntimeClassName != "kata" || p.Spec.DNSPolicy != corev1.DNSNone {
		t.Errorf("%+v", p.Spec)
	}
	if !slices.Equal(a.SecurityContext.Capabilities.Add, []corev1.Capability{"NET_ADMIN", "MKNOD", "SETUID", "SETGID"}) {
		t.Errorf("%+v", a.SecurityContext)
	}
	if len(p.Spec.Volumes) != 7 || *p.Spec.Volumes[0].Secret.DefaultMode != 0o400 || p.Labels[KernelLabel] != "" {
		t.Errorf("%+v", p)
	}

	// Below `vm`: never on a node with a keeper or the core.
	run.Level, run.RuntimeClass = v1alpha1.LevelContainer, ""
	p = AgentPod(Config{System: system}, someKeeper(), run, spec, nil)
	if *container(t, p, "agent").SecurityContext.AllowPrivilegeEscalation || p.Labels[KernelLabel] != KernelShared || p.Spec.RuntimeClassName != nil {
		t.Errorf("%+v", p)
	}
	inRuns := map[string]string{ManagedLabel: ManagedRun}
	terms := p.Spec.Affinity.PodAntiAffinity.RequiredDuringSchedulingIgnoredDuringExecution
	if len(terms) != 2 || !maps.Equal(terms[0].LabelSelector.MatchLabels, map[string]string{PartLabel: PartKeeper}) || !maps.Equal(terms[0].NamespaceSelector.MatchLabels, inRuns) ||
		!maps.Equal(terms[1].LabelSelector.MatchLabels, map[string]string{PartLabel: PartCore}) || terms[1].NamespaceSelector != nil || !slices.Equal(terms[1].Namespaces, []string{system}) {
		t.Errorf("%+v", terms)
	}
	// A pod of somebody else with our label keeps no keeper away.
	terms = keeperPod(Config{}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, false).Spec.Affinity.PodAntiAffinity.RequiredDuringSchedulingIgnoredDuringExecution
	if len(terms) != 1 || !maps.Equal(terms[0].LabelSelector.MatchLabels, map[string]string{KernelLabel: KernelShared}) || !maps.Equal(terms[0].NamespaceSelector.MatchLabels, inRuns) {
		t.Errorf("%+v", terms)
	}
	if keeperPod(Config{}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, false).Spec.Affinity == nil || keeperPod(Config{}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, true).Spec.Affinity != nil {
		t.Error("a keeper goes where a shared kernel is, or asks for a second node that is not there")
	}
	// It goes first to the nodes that the container of a run cannot have, and waits for none of them.
	near := keeperPod(Config{System: system}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, false).Spec.Affinity.PodAffinity
	if len(near.RequiredDuringSchedulingIgnoredDuringExecution) != 0 || len(near.PreferredDuringSchedulingIgnoredDuringExecution) != 2 ||
		asJSON(near.PreferredDuringSchedulingIgnoredDuringExecution[0].PodAffinityTerm) != asJSON(p.Spec.Affinity.PodAntiAffinity.RequiredDuringSchedulingIgnoredDuringExecution[0]) ||
		asJSON(near.PreferredDuringSchedulingIgnoredDuringExecution[1].PodAffinityTerm) != asJSON(p.Spec.Affinity.PodAntiAffinity.RequiredDuringSchedulingIgnoredDuringExecution[1]) {
		t.Errorf("%+v", near)
	}
	spec.SharedNode = true
	if AgentPod(Config{System: system}, someKeeper(), run, spec, nil).Spec.Affinity != nil {
		t.Error("the one node of the cluster is refused although the policy accepts it")
	}
}

// The files of root of an agent lie in a folder that the image cannot give, since nothing can write into the image.
func TestTheFoldersOfAnAgent(t *testing.T) {
	const here = "../../../apps/Aviary/Resources/agents"
	for id, want := range map[string][]string{"claude-code": {"/etc/claude-code"}, "codex": nil, "nobody": nil, "../agents/claude-code": nil, "": nil} {
		got, err := foldersOf(here, v1alpha1.Program{Kind: "agent", Agent: id})
		if err != nil || !slices.Equal(got, want) {
			t.Errorf("%q: %q, %v", id, got, err)
		}
	}
	p := AgentPod(Config{System: system}, someKeeper(), prepared(), usualPolicy().Spec, nil, "/etc/claude-code")
	mounts, volume := container(t, p, "agent").VolumeMounts, p.Spec.Volumes[len(p.Spec.Volumes)-1]
	if m := mounts[len(mounts)-1]; m.MountPath != "/etc/claude-code" || m.Name != volume.Name || m.ReadOnly || volume.EmptyDir == nil {
		t.Errorf("%+v %+v", m, volume)
	}
}

func TestTheKeeperOfALine(t *testing.T) {
	p := keeperPod(Config{KeeperImage: keeperI}, runNS, "run_x", "keeper-run-x", "keeper-link-x", firstKeeper, false)
	before := len(p.Spec.Containers)
	withLine(Config{KeeperImage: keeperI}, &p.Spec)
	line, users := container(t, p, "line"), map[int64]bool{}
	for _, c := range p.Spec.Containers {
		users[*c.SecurityContext.RunAsUser] = true
		for _, m := range c.VolumeMounts {
			for _, other := range []string{"keeper", "injector"} {
				pair := other + "-line"
				if (m.Name == pair) != strings.HasSuffix(m.MountPath, "/"+pair) || m.Name == pair && c.Name != other && c.Name != "line" {
					t.Errorf("%s has the folder %s", c.Name, pair)
				}
			}
		}
	}
	if len(p.Spec.Containers) != before+1 || len(users) != before+1 || line.Image != keeperI || len(line.VolumeMounts) != 2 || len(line.Env) != 0 ||
		!*line.SecurityContext.ReadOnlyRootFilesystem || len(line.SecurityContext.Capabilities.Add) != 0 {
		t.Errorf("%+v", line)
	}
}

// The cluster gives a keeper the time that the keeper counts on.
func TestTheKeeperHasItsTimeToEnd(t *testing.T) {
	for _, number := range []int32{firstKeeper, 2} {
		p := keeperPod(Config{}, runNS, "run_x", "keeper-run-x", "keeper-link-x", number, false)
		if got := time.Duration(*p.Spec.TerminationGracePeriodSeconds) * time.Second; got != contract.KeeperGrace {
			t.Errorf("keeper %d has %v and counts on %v", number, got, contract.KeeperGrace)
		}
	}
}

// The login of a registry goes into the namespace of the run for the kubelet, and into no container.
func TestTheLoginOfARegistry(t *testing.T) {
	none := usual(t)
	none.running()
	for _, p := range []string{"keeper", "agent", "probe"} {
		if got := there[corev1.Pod](none, runNS, p).Spec.ImagePullSecrets; got != nil {
			t.Errorf("without a login %s names %v", p, got)
		}
	}
	c := usual(t)
	c.r.Config.PullLogin = []byte(`{"auths":{"r.example.com":{}}}`)
	c.running()
	s := there[corev1.Secret](c, runNS, "registry")
	if s.Type != corev1.SecretTypeDockerConfigJson || string(s.Data[corev1.DockerConfigJsonKey]) != string(c.r.Config.PullLogin) {
		t.Errorf("%s %q", s.Type, s.Data)
	}
	for _, name := range []string{"keeper", "agent", "probe"} {
		p := there[corev1.Pod](c, runNS, name)
		if len(p.Spec.ImagePullSecrets) != 1 || p.Spec.ImagePullSecrets[0].Name != "registry" {
			t.Errorf("%s names %v", name, p.Spec.ImagePullSecrets)
		}
		for _, v := range p.Spec.Volumes {
			if v.Secret != nil && v.Secret.SecretName == "registry" {
				t.Errorf("%s mounts the login", name)
			}
		}
	}
}
