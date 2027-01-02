package runs

import (
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// keyed is a cluster with a run that has one key for requests, and the Secret `work` with the value beside it.
func keyed(t *testing.T, value string, change ...func(*v1alpha1.Run)) *cluster {
	t.Helper()
	c := usual(t, append([]func(*v1alpha1.Run){func(r *v1alpha1.Run) {
		r.Spec.Secrets = []v1alpha1.SecretRequest{{
			Name:   "git",
			Use:    v1alpha1.SecretUse{Hosts: []v1alpha1.Host{"api.example.com"}, Header: "authorization", Variable: "KEY"},
			Source: &v1alpha1.SecretSource{KubernetesSecret: v1alpha1.SecretKey{Name: "work", Key: "token"}},
		}}
	}}, change...)...)
	if err := c.raw.Create(ctx, &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "work", Labels: map[string]string{v1alpha1.AllowLabel: "use"},
			Annotations: map[string]string{v1alpha1.HostsAnnotation: "api.example.com, git.example.com"}},
		Data: map[string][]byte{"token": []byte(value), "login": []byte("me:the-login")},
	}); err != nil {
		t.Fatal(err)
	}
	return c
}

// noCopy wants that nothing of a key is in the namespace of the run and that no pod was made.
func (c *cluster) noCopy() {
	c.t.Helper()
	var copies corev1.SecretList
	if err := c.raw.List(ctx, &copies, client.InNamespace(runNS)); err != nil || len(copies.Items) > 0 {
		c.t.Errorf("a copy was made: %v, %d", err, len(copies.Items))
	}
	if there[corev1.Pod](c, runNS, "keeper") != nil {
		c.t.Error("a pod was made")
	}
}

func cloned(r *v1alpha1.Run) {
	r.Spec.Inputs = &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: "https://git.example.com/team/a.git",
		KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "login"}}}
}

// Where runs may stand beside keepers, a keeper with a key still keeps every shared kernel off its node.
func TestAKeeperWithAKeyStandsAloneOnASharedNode(t *testing.T) {
	for name, change := range map[string]func(*v1alpha1.Run){
		"secret": func(*v1alpha1.Run) {},
		"clone":  func(r *v1alpha1.Run) { r.Spec.Secrets = nil; cloned(r) },
		"none":   func(r *v1alpha1.Run) { r.Spec.Secrets = nil },
	} {
		t.Run(name, func(t *testing.T) {
			c := keyed(t, "the-value", change)
			c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.SharedNode = true })
			c.running()
			a := there[corev1.Pod](c, runNS, "keeper").Spec.Affinity
			if name == "none" {
				if a != nil {
					t.Errorf("a run without keys changed: %s", asJSON(a))
				}
				return
			}
			if a == nil || asJSON(a) != asJSON(awayFrom(podsOfRuns(KernelLabel, KernelShared))) {
				t.Errorf("the keeper with a key may stand beside a container: %s", asJSON(a))
			}
		})
	}
}

func TestACloneLoginNeedsTheLevelVMOnASharedNode(t *testing.T) {
	c := keyed(t, "the-value", func(r *v1alpha1.Run) {
		r.Spec.Secrets, r.Spec.Level = nil, v1alpha1.LevelContainer
		cloned(r)
	})
	c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.SharedNode = true })
	c.step()
	if run := c.wantState(v1alpha1.StateFailed); run.Status.Failure.Code != "not_offered" {
		t.Errorf("%+v", run.Status.Failure)
	}
	c.noCopy()
}

func TestAValueThatNoKeeperTakes(t *testing.T) {
	for name, tc := range map[string]struct {
		value   string
		lineEnd bool
	}{
		"line end": {value: "stand-in-value\n", lineEnd: true},
		"windows":  {value: "stand-in-value\r\n", lineEnd: true},
		"short":    {value: "7-bytes"},
		"long":     {value: strings.Repeat("v", 16385)},
		"space":    {value: "stand-in value"},
		"not text": {value: "stand-in-\x00value"},
		"beyond":   {value: "stand-in-välue"},
	} {
		t.Run(name, func(t *testing.T) {
			c := keyed(t, tc.value)
			c.step()
			why := c.wantState(v1alpha1.StateFailed).Status.Failure.Message
			if !strings.Contains(why, `"work"`) || !strings.Contains(why, `"token"`) || strings.Contains(why, "line end") != tc.lineEnd {
				t.Error(why)
			}
			if strings.Contains(asJSON(c.run()), "stand-in") || strings.Contains(why, tc.value) {
				t.Error("the value is in the Run")
			}
			c.noCopy()
		})
	}
	for _, value := range []string{"8-bytes!", strings.Repeat("v", 16384)} {
		keyed(t, value).running()
	}
}

// A namespace that does not go keeps the copy of the key. The Run may go, but never with the word that all is gone.
func TestANamespaceThatHangsIsNotCalledGone(t *testing.T) {
	c := keyed(t, "the-value")
	c.running()
	ns := there[corev1.Namespace](c, "", runNS)
	ns.Finalizers = []string{"test/still-there"}
	if err := c.raw.Update(ctx, ns); err != nil {
		t.Fatal(err)
	}
	c.kubelet("keeper", "keeper", corev1.PodSucceeded, ended(0, exited, c.now))
	for range 20 {
		c.step()
		if ns = there[corev1.Namespace](c, "", runNS); ns.DeletionTimestamp != nil {
			break
		}
	}
	if ns.DeletionTimestamp == nil {
		t.Fatal("the namespace was not deleted")
	}
	// The API server's time of the deletion is that of the real clock. The run ended at that moment too, so that its
	// day is not over.
	run := c.run()
	run.Status.EndedAt = &metav1.Time{Time: ns.DeletionTimestamp.Time}
	if err := c.raw.Status().Update(ctx, run); err != nil {
		t.Fatal(err)
	}
	c.now = ns.DeletionTimestamp.Add(stuckLimit + time.Second)
	c.steps(2)
	why := apimeta.FindStatusCondition(c.run().Status.Conditions, v1alpha1.NamespaceRemoved)
	if why == nil || why.Status != metav1.ConditionFalse || !strings.Contains(why.Message, runNS) {
		t.Fatalf("%+v", c.run().Status.Conditions)
	}
	version := c.run().ResourceVersion
	if out := c.step(); c.run().ResourceVersion != version || out.RequeueAfter > refreshEvery {
		t.Errorf("written again, or looked at too late: %v", out.RequeueAfter)
	}
	ns.Finalizers = nil
	if err := c.raw.Update(ctx, ns); err != nil {
		t.Fatal(err)
	}
	c.step()
	if !apimeta.IsStatusConditionTrue(c.run().Status.Conditions, v1alpha1.NamespaceRemoved) {
		t.Errorf("%+v", c.run().Status.Conditions)
	}
}

// theCopies are the Secrets of the run's namespace that hold the key.
func (c *cluster) theCopies() (out []corev1.Secret) {
	c.t.Helper()
	var all corev1.SecretList
	if err := c.raw.List(ctx, &all, client.InNamespace(runNS)); err != nil {
		c.t.Fatal(err)
	}
	for _, s := range all.Items {
		if _, has := s.Data["git"]; has {
			out = append(out, s)
		}
	}
	return out
}

// A start that is tried again leaves no second copy of the key: the first value read holds.
func TestARefusedStartKeepsOneCopy(t *testing.T) {
	c := keyed(t, "the-first-value")
	refused := true
	c.fail = func(call string) error {
		if refused && call == "create pods "+runNS+"/keeper" {
			return errors.New("exceeded quota")
		}
		return nil
	}
	tries := 0
	for range 20 {
		if _, err := c.r.Reconcile(ctx, ctrl.Request{NamespacedName: refName}); err != nil {
			tries++
			source := there[corev1.Secret](c, "team", "work")
			source.Data["token"] = []byte("the-next-value")
			if err := c.raw.Update(ctx, source); err != nil {
				t.Fatal(err)
			}
		}
		if tries == 4 {
			break
		}
	}
	if copies := c.theCopies(); tries != 4 || len(copies) != 1 || copies[0].Name != "given" {
		t.Fatalf("%d tries, %d copies", tries, len(copies))
	}
	refused = false
	c.running()
	copies := c.theCopies()
	if len(copies) != 1 || string(copies[0].Data["git"]) != "the-first-value" {
		t.Fatalf("%d copies", len(copies))
	}
	pod := there[corev1.Pod](c, runNS, "keeper")
	if !slices.ContainsFunc(pod.Spec.Volumes, func(v corev1.Volume) bool { return v.Name == "given" && v.Secret.SecretName == "given" }) {
		t.Errorf("%s", asJSON(pod.Spec.Volumes))
	}
}

// A Secret of the name that the operator did not make is never given to an injector.
func TestACopyThatIsNotOursIsRefused(t *testing.T) {
	c := keyed(t, "the-value")
	put := false
	c.fail = func(call string) error {
		if !put && strings.HasPrefix(call, "create secrets "+runNS+"/given") {
			put = true
			return c.raw.Create(ctx, &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Namespace: runNS, Name: "given"},
				Data: map[string][]byte{"git": []byte("another-value")}})
		}
		return nil
	}
	for range 20 {
		c.step()
		if c.run().Status.State == v1alpha1.StateFailed {
			break
		}
	}
	run := c.wantState(v1alpha1.StateFailed)
	if !put || !strings.Contains(run.Status.Failure.Message, `"given"`) || strings.Contains(asJSON(run), "-value") {
		t.Errorf("%v %+v", put, run.Status.Failure)
	}
	if there[corev1.Pod](c, runNS, "keeper") != nil {
		t.Error("a pod was made")
	}
}

// A Run that somebody wrote by hand, in a shape that no keeper takes, gets no copy of the key.
func TestAShapeThatNoKeeperTakes(t *testing.T) {
	for name, change := range map[string]func(*v1alpha1.SecretUse){
		"no variable": func(u *v1alpha1.SecretUse) { u.Variable = "" },
		"text after":  func(u *v1alpha1.SecretUse) { u.Format = "{secret};v=1" },
		"no place":    func(u *v1alpha1.SecretUse) { u.Format = "Bearer" },
		"two places":  func(u *v1alpha1.SecretUse) { u.Format = "{secret}{secret}" },
	} {
		t.Run(name, func(t *testing.T) {
			c := keyed(t, "the-value", func(r *v1alpha1.Run) { change(&r.Spec.Secrets[0].Use) })
			c.step()
			if run := c.wantState(v1alpha1.StateFailed); run.Status.Failure.Code != "not_offered" {
				t.Errorf("%+v", run.Status.Failure)
			}
			if slices.ContainsFunc(c.calls, func(call string) bool { return strings.HasPrefix(call, "get secrets team/") }) {
				t.Error("the source was read")
			}
			c.noCopy()
		})
	}
	keyed(t, "the-value", func(r *v1alpha1.Run) { r.Spec.Secrets[0].Use.Format = "Bearer {secret}" }).running()
}

// A sealed value needs no encryption at rest, and no Secret is read or made for it.
func TestARunThatWaitsForASealedKey(t *testing.T) {
	sealed := func(r *v1alpha1.Run) {
		r.Spec.Secrets = []v1alpha1.SecretRequest{{Name: "token", Use: v1alpha1.SecretUse{Hosts: []v1alpha1.Host{"api.example.com"}, Header: "x-api-key", Variable: "KEY"}}}
	}
	for word, starts := range map[v1alpha1.SecretsMode]bool{"": false, v1alpha1.SecretsRefuse: false, v1alpha1.SecretsSealed: true, v1alpha1.SecretsAllow: true} {
		c := usual(t, sealed)
		c.policyIs(func(p *v1alpha1.ClusterPolicy) { p.Spec.Secrets = word })
		c.steps(4)
		keeper := there[corev1.Pod](c, runNS, "keeper")
		if (keeper != nil) != starts {
			t.Errorf("%q: %+v", word, c.run().Status.Failure)
		}
		if !starts {
			c.wantState(v1alpha1.StateFailed)
			continue
		}
		if there[corev1.Secret](c, runNS, givenSecret) != nil || strings.Contains(strings.Join(c.calls, "\n"), "get secrets team/") {
			t.Errorf("%q: a Secret stands for a sealed value", word)
		}
	}
}
