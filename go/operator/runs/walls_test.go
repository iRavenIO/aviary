package runs

import (
	"crypto/tls"
	"crypto/x509"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/link"
	corev1 "k8s.io/api/core/v1"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
)

func pinOf(t *testing.T, cert, key []byte) string {
	t.Helper()
	pair, err := tls.X509KeyPair(cert, key)
	if err != nil {
		t.Fatal(err)
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		t.Fatal(err)
	}
	return bare(link.PinOf(leaf))
}

func TestTheProbe(t *testing.T) {
	c := usual(t)
	c.steps(3)
	if there[corev1.Pod](c, runNS, "agent") == nil || there[corev1.Pod](c, runNS, "probe") != nil {
		t.Fatal("a probe before its keeper has an address")
	}
	c.running()
	keeper, probe := there[corev1.Pod](c, runNS, "keeper"), there[corev1.Pod](c, runNS, "probe")
	told, own := c.told()
	walls := told.Walls
	var others []string
	for _, o := range walls.Others {
		others = append(others, o.Name+" "+o.Address)
		if !o.ConfirmedAt.Equal(c.now) {
			t.Errorf("%s was confirmed at %s", o.Name, o.ConfirmedAt)
		}
	}
	if want := []string{"api-server 10.43.0.1:443", "internet 198.51.100.7:443", "system 10.42.0.9:8445"}; !slices.Equal(others, want) {
		t.Errorf("%q", others)
	}
	if e := walls.Others[0].Endpoints; !slices.Equal(e, []string{"192.0.2.10:6443"}) || walls.Others[1].Endpoints != nil {
		t.Errorf("behind the API server: %q", e)
	}
	if len(walls.Nodes) != 1 || walls.Nodes[0].Name != "n1" || walls.Nodes[0].Address != "192.0.2.7:10250" {
		t.Errorf("%+v", walls.Nodes)
	}
	if !slices.Equal(walls.Listen, []string{"pod-ip:7444"}) || walls.Reports != "pod-ip:7445" || walls.Every != 10 {
		t.Errorf("%+v", walls)
	}

	// Each of the two knows the other by the key that the other has, and the machine has neither.
	v := probe.Spec.Volumes
	keys := there[corev1.Secret](c, runNS, v[0].Secret.SecretName)
	if len(v) != 1 || !strings.HasPrefix(keys.Name, "probe-link") || len(keys.Data) != 2 || walls.Probe != pinOf(t, keys.Data["tls.crt"], keys.Data["tls.key"]) {
		t.Errorf("the keeper knows another probe than %s", keys.Name)
	}
	args := probe.Spec.Containers[0].Args
	pin := args[slices.Index(args, "--pin")+1]
	if pin != pinOf(t, own.Data["tls.crt"], own.Data["tls.key"]) || pin == walls.Probe {
		t.Error("the probe knows another keeper")
	}
	for _, p := range []string{"agent", "keeper"} {
		for _, v := range there[corev1.Pod](c, runNS, p).Spec.Volumes {
			if v.Secret != nil && v.Secret.SecretName == keys.Name {
				t.Errorf("%s has the key of the probe", p)
			}
		}
	}

	// It tries all of it, on the node of the machine, behind the machine's rule.
	tried := args[slices.Index(args, "--")+1:]
	if want := []string{"10.42.1.17:7444", "10.43.0.1:443", "198.51.100.7:443", "10.42.0.9:8445"}; !slices.Equal(tried, want) {
		t.Errorf("%q", tried)
	}
	agent := there[corev1.Pod](c, runNS, "agent")
	near := probe.Spec.Affinity.PodAffinity.RequiredDuringSchedulingIgnoredDuringExecution
	if probe.Labels[WallLabel] != WallMachine || agent.Labels[WallLabel] != WallMachine || keeper.Labels[WallLabel] != "" ||
		len(near) != 1 || near[0].TopologyKey != "kubernetes.io/hostname" || near[0].LabelSelector.MatchLabels[PartLabel] != PartAgent {
		t.Errorf("the probe does not stand where the machine stands: %v %v", probe.Labels, near)
	}
	for _, p := range []*corev1.Pod{agent, probe} {
		if !slices.ContainsFunc(p.Spec.Containers[0].Env, func(e corev1.EnvVar) bool {
			return e.Name == "HOST_IP" && e.ValueFrom.FieldRef.FieldPath == "status.hostIP"
		}) {
			t.Errorf("%s does not know its node", p.Name)
		}
	}

}

// Without somebody behind each address nothing would be proven, so no program starts.
func TestNoKeeperWithoutTargets(t *testing.T) {
	for _, name := range []string{targetAPIServer, targetCore, targetOutside} {
		c := usual(t)
		c.silent = []string{name}
		c.steps(4)
		run := c.wantState(v1alpha1.StatePreparing)
		if there[corev1.Pod](c, runNS, "keeper") != nil {
			t.Errorf("a keeper starts while nobody answers for %s", name)
		}
		if why := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.KeeperCanStart); why == nil || why.Status != "False" || !strings.Contains(why.Message, "nobody answers for "+name) {
			t.Errorf("the run does not say why it waits: %+v", why)
		}
		c.silent = nil
		c.running()
		if !apimeta.IsStatusConditionTrue(c.run().Status.Conditions, v1alpha1.KeeperCanStart) {
			t.Error("the run still says that no keeper can start")
		}
	}
	c := usual(t)
	c.silent = []string{targetCore}
	c.steps(3)
	c.now = c.now.Add(preparingLimit + time.Minute)
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); !strings.Contains(run.Status.Failure.Message, "nobody answers for system") {
		t.Errorf("%+v", run.Status.Failure)
	}
}

// Without a kubelet that answers the run goes on, and the keeper gives no root in it.
func TestASilentKubelet(t *testing.T) {
	c := usual(t)
	c.silent = []string{"n1"}
	c.running()
	if told, _ := c.told(); told.Walls.Nodes == nil || len(told.Walls.Nodes) != 0 || len(told.Walls.Others) != 3 {
		t.Errorf("%+v", told.Walls)
	}
}

func TestAnOutsideThatIsInside(t *testing.T) {
	for _, address := range []string{"10.43.0.5:443", "[::ffff:10.43.0.5]:443", "[::ffff:192.168.1.1]:443", "0.0.0.0:443", "192.0.2.7:443", "192.168.1.1:443", "127.0.0.1:443", "169.254.169.254:80", "example.com:443", ""} {
		c := usual(t)
		p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
		p.Spec.OutsideTarget = address
		if err := c.raw.Update(ctx, p); err != nil {
			t.Fatal(err)
		}
		c.steps(4)
		if there[corev1.Pod](c, runNS, "keeper") != nil {
			t.Errorf("%q counts as the internet", address)
		}
	}
}

func TestHowAKeeperEnds(t *testing.T) {
	for _, k := range []struct {
		code    int32
		message string
		state   v1alpha1.RunState
		reason  v1alpha1.EndReason
		broken  bool
	}{
		{0, exited, v1alpha1.StateCompleted, v1alpha1.EndExited, false},
		{1, `{"fault":"the run cannot be read"}`, v1alpha1.StateFailed, v1alpha1.EndNotStarted, false},
		{3, `{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","log":"whole"}`, v1alpha1.StateFailed, v1alpha1.EndNotStarted, false},
		{4, `{"state":"interrupted","end":{"reason":"stopped","exit_status":143,"signal":"SIGTERM"},"log":"whole"}`, v1alpha1.StateInterrupted, v1alpha1.EndStopped, false},
		{5, strings.Replace(exited, "whole", "broken", 1), v1alpha1.StateCompleted, v1alpha1.EndExited, true},
		{5, exited, v1alpha1.StateCompleted, v1alpha1.EndExited, true},
		{5, "no message", v1alpha1.StateInterrupted, v1alpha1.EndKeeperLost, true},
		// No word that counts. The next keeper writes the end.
		{1, exited, v1alpha1.StateRunning, "", false},
		{2, "", v1alpha1.StateRunning, "", false},
		{137, exited, v1alpha1.StateRunning, "", false},
	} {
		c := usual(t)
		c.running()
		c.kubelet("keeper", "keeper", corev1.PodFailed, ended(k.code, k.message, c.now))
		c.step()
		run := c.wantState(k.state)
		if k.reason == "" {
			c.steps(2)
			if run := c.run(); run.Status.End != nil || run.Status.Keeper.Number != 2 {
				t.Errorf("status %d with %q: %+v", k.code, k.message, run.Status)
			}
			continue
		}
		if run.Status.End.Reason != k.reason || apimeta.IsStatusConditionFalse(run.Status.Conditions, v1alpha1.LogWhole) != k.broken {
			t.Errorf("status %d with %q: %+v", k.code, k.message, run.Status)
		}
	}
	// The cause comes in a word, and the sentence is the operator's own.
	for word, says := range map[string]string{"visitor": "could not be started. Somebody reached a part", "<b>anything": "could not be started."} {
		c := usual(t)
		c.running()
		c.kubelet("keeper", "keeper", corev1.PodFailed, ended(3, `{"state":"failed","end":{"reason":"not_started"},"failure":"start_failed","cause":"`+word+`","log":"whole"}`, c.now))
		c.step()
		if got := c.wantState(v1alpha1.StateFailed).Status.Failure.Message; !strings.Contains(got, says) || strings.Contains(got, "<b>") {
			t.Errorf("%q: %q", word, got)
		}
	}
}
