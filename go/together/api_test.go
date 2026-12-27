//go:build envtest

package together

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/go-logr/logr/funcr"
	"github.com/iRavenIO/aviary/go/core/front"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	"github.com/iRavenIO/aviary/go/operator/runs"
	"github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	"sigs.k8s.io/controller-runtime/pkg/metrics/server"
)

const system = "aviary-system"

// api is front.API against the API server, as one person.
type api struct {
	client *http.Client
	host   string
}

func (a api) Do(ctx context.Context, method, path string, body []byte) (int, []byte, error) {
	r, err := http.NewRequestWithContext(ctx, method, a.host+path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	r.Header.Set("Content-Type", "application/json")
	if method == http.MethodPatch {
		r.Header.Set("Content-Type", "application/merge-patch+json")
	}
	answer, err := a.client.Do(r)
	if err != nil {
		return 0, nil, err
	}
	defer func() { _ = answer.Body.Close() }()
	b, err := io.ReadAll(answer.Body)
	return answer.StatusCode, b, err
}

// chart gives the objects of the chart, without what only runs on nodes.
func chart(t *testing.T) (list []*unstructured.Unstructured) {
	t.Helper()
	image := "registry.invalid/a@sha256:" + strings.Repeat("0", 64)
	args := []string{"template", "aviary", "../../chart", "--namespace", system}
	for _, v := range []string{"image=" + image, "keeperImage=" + image, "network.clusterRanges={10.0.0.0/8}", "network.apiServer.ranges={192.0.2.1/32}",
		"relay.clientRanges={192.0.2.1/32}", "clusterPolicy.outsideTarget=198.51.100.7:443", "clusterPolicy.levels[0].name=container",
		"clusterPolicy.images[0].name=base", "clusterPolicy.images[0].reference=" + podImage, "clusterPolicy.images[0].for={command}"} {
		args = append(args, "--set", v)
	}
	out, err := exec.Command("helm", args...).Output()
	if err != nil {
		t.Fatalf("helm: %v", err)
	}
	decoder := utilyaml.NewYAMLOrJSONDecoder(bytes.NewReader(out), 4096)
	for {
		u := &unstructured.Unstructured{}
		if err := decoder.Decode(&u.Object); err == io.EOF {
			return list
		} else if err != nil {
			t.Fatal(err)
		}
		switch u.GetKind() {
		case "", "CustomResourceDefinition", "Job", "Deployment":
			continue
		}
		list = append(list, u)
	}
}

// kubelet plays the nodes: every pod of a run runs and is ready, at this machine's own address.
func kubelet(ctx context.Context, c client.Client) {
	for ctx.Err() == nil {
		var pods corev1.PodList
		_ = c.List(ctx, &pods)
		for _, p := range pods.Items {
			if p.Namespace == system || p.Status.Phase != "" && p.Status.Phase != corev1.PodPending {
				continue
			}
			p.Status = corev1.PodStatus{Phase: corev1.PodRunning, PodIP: "127.0.0.1", PodIPs: []corev1.PodIP{{IP: "127.0.0.1"}},
				Conditions: []corev1.PodCondition{{Type: corev1.PodReady, Status: corev1.ConditionTrue}}}
			for _, box := range p.Spec.Containers {
				p.Status.ContainerStatuses = append(p.Status.ContainerStatuses, corev1.ContainerStatus{Name: box.Name, Ready: true,
					Image: box.Image, ImageID: box.Image, State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{StartedAt: metav1.Now()}}})
			}
			_ = c.Status().Update(ctx, &p) // a conflict is tried again in the next round
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// mirror gives the core's folder what the operator writes for it on the server. The address of a keeper's service
// is that of the keeper here.
func mirror(ctx context.Context, c client.Client, folder string, keepers *sync.Map) {
	for ctx.Err() == nil {
		var maps corev1.ConfigMapList
		_ = c.List(ctx, &maps, client.InNamespace(system))
		for _, m := range maps.Items {
			if !strings.HasPrefix(m.Name, "run-") {
				continue
			}
			var file map[string]any
			if json.Unmarshal([]byte(m.Data["run.json"]), &file) != nil {
				continue
			}
			if _, told := file["keeper_address"]; told {
				here, known := keepers.Load(file["uid"])
				if !known {
					delete(file, "keeper_address")
				} else {
					file["keeper_address"] = here
				}
			}
			text, _ := json.Marshal(file)
			at := filepath.Join(folder, "configmaps", m.Name)
			if os.MkdirAll(at, 0o700) == nil && os.WriteFile(at+"/.next", text, 0o600) == nil {
				_ = os.Rename(at+"/.next", at+"/run.json")
			}
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// TestARunOnAnAPIServer: a person makes a run with files and an access to it with front, the operator's loop
// makes its pods with its own account, the real keeper and core run them on this machine, and `aviary-run`
// follows one to its end and stops another. The kubelet and the machine are stand-ins.
func TestARunOnAnAPIServer(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	never := false // never the cluster of a kubeconfig
	env := &envtest.Environment{UseExistingCluster: &never, CRDDirectoryPaths: []string{"../../chart/files/crds"}, ErrorIfCRDPathMissing: true}
	env.ControlPlane.GetAPIServer().Configure().Set("authorization-mode", "RBAC")
	admin, err := env.Start()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = env.Stop() })
	scheme := must[*runtime.Scheme](t)(runs.Scheme())
	as := func(user string) *rest.Config {
		cfg := rest.CopyConfig(admin)
		if user != "" {
			cfg.Impersonate = rest.ImpersonationConfig{UserName: user, Groups: []string{"system:authenticated"}}
		}
		return cfg
	}
	root := must[client.Client](t)(client.New(admin, client.Options{Scheme: scheme}))
	create := func(o client.Object) {
		t.Helper()
		if err := root.Create(ctx, o); err != nil {
			t.Fatalf("%T %s: %v", o, o.GetName(), err)
		}
	}

	shared := newCore(t)
	for _, name := range []string{system, "team"} {
		create(&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name}})
	}
	for _, o := range chart(t) {
		create(o)
	}
	create(&rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "aviary-runs"}, Rules: []rbacv1.PolicyRule{
		{APIGroups: []string{"aviary.iraven.io"}, Resources: []string{"runs"}, Verbs: []string{"create", "get", "list", "watch", "patch", "delete", "use"}},
		{APIGroups: []string{"aviary.iraven.io"}, Resources: []string{"runaccesses"}, Verbs: []string{"create", "get", "list", "delete"}}}})
	create(&rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "alice"}, Subjects: []rbacv1.Subject{{Kind: "User", APIGroup: rbacv1.GroupName, Name: "alice"}},
		RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: "aviary-runs"}})
	node := &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "node-a"}}
	create(node)
	node.Status.Addresses = []corev1.NodeAddress{{Type: corev1.NodeInternalIP, Address: "192.0.2.10"}}
	if err := root.Status().Update(ctx, node); err != nil {
		t.Fatal(err)
	}
	// What the core writes of its keys, and its pod.
	keys := map[string]string{"mark.json": "{}"}
	eventually(t, "the keys of the core", func() bool {
		b, err := os.ReadFile(shared.folder + "/place/configmaps/core-keys/keys.json")
		keys["keys.json"] = string(b)
		return err == nil
	})
	create(&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "core-keys"}, Data: keys})
	pod := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "core-0", Labels: map[string]string{runs.PartLabel: runs.PartCore}},
		Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "core", Image: "x"}}}}
	create(pod)
	pod.Status = corev1.PodStatus{Phase: corev1.PodRunning, PodIP: "10.0.0.9", PodIPs: []corev1.PodIP{{IP: "10.0.0.9"}}}
	if err := root.Status().Update(ctx, pod); err != nil {
		t.Fatal(err)
	}

	// The operator's loop, as cmd/aviary-operator starts it, with its own account.
	var refused sync.Map
	ctrl.SetLogger(funcr.New(func(prefix, args string) {
		if strings.Contains(args, "forbidden") {
			refused.Store(prefix+args, true)
		}
	}, funcr.Options{}))
	mgr, err := ctrl.NewManager(as("system:serviceaccount:"+system+":aviary-operator"), ctrl.Options{Scheme: scheme, Cache: runs.Cache(),
		Client: client.Options{Cache: &client.CacheOptions{DisableFor: runs.Uncached()}}, Metrics: server.Options{BindAddress: "0"}})
	if err != nil {
		t.Fatal(err)
	}
	guard := &runs.Guard{Client: mgr.GetClient(), Live: mgr.GetAPIReader(), System: system, Now: time.Now}
	everybody := func(_ context.Context, asked []netcheck.Target) (out []netcheck.Confirmed) {
		for _, a := range asked {
			out = append(out, netcheck.Confirmed{Target: a, ConfirmedAt: time.Now()})
		}
		return out
	}
	loops := &runs.Runs{Client: mgr.GetClient(), Live: mgr.GetAPIReader(), Holds: guard.Check, Now: time.Now, Confirm: everybody,
		Version: func(context.Context) (string, error) { return "v1.33.0", nil },
		Config: runs.Config{APITarget: "10.0.0.1:443", System: system, KeeperImage: podImage, MaxRuns: 2,
			Ranges: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")}, APIServer: []netip.Prefix{netip.MustParsePrefix("192.0.2.1/32")}}}
	if err := loops.SetUp(mgr); err != nil {
		t.Fatal(err)
	}
	managed := make(chan error, 1)
	go func() { managed <- mgr.Start(ctx) }()
	defer func() { cancel(); <-managed }()
	keepers := &sync.Map{}
	go kubelet(ctx, root)
	go mirror(ctx, root, shared.folder+"/place", keepers)

	// A run is taken only a minute after the rule was made.
	for i := 0; ; i++ {
		from, err := guard.Check(ctx)
		if err == nil && time.Now().After(from.Add(time.Second)) {
			break
		}
		if i == 150 {
			t.Fatalf("the operator takes no run: %v", err)
		}
		time.Sleep(time.Second)
	}

	host := must[*http.Client](t)(rest.HTTPClientFor(as("alice")))
	person := front.Front{API: api{host, strings.TrimSuffix(admin.Host, "/")}, Namespace: "team"}
	caller := &http.Client{Transport: session.Client{Own: shared.person, Fingerprint: shared.fingerprint}.Transport(new(net.Dialer).DialContext, 1)}
	defer caller.CloseIdleConnections()
	state := func(id string) run.State {
		answer, err := caller.Get("https://" + shared.calls + "/runs/" + id)
		if err != nil {
			return ""
		}
		defer func() { _ = answer.Body.Close() }()
		var out run.Run
		_ = json.NewDecoder(answer.Body).Decode(&out)
		return out.State
	}

	// follow makes a run of the program and shows it with `aviary-run follow`.
	follow := func(key, program string) (*place, string, front.Made, *process) {
		t.Helper()
		body := asJSON(t, map[string]any{"program": map[string]any{"kind": "command", "argv": []string{"/bin/sh", "-c", program}},
			"interaction": "none", "life": "task", "level": "container", "results": map[string]any{"changes": false},
			"inputs": map[string]any{"files": map[string]any{"kind": "git", "url": "https://git.example.com/team/app.git"}}})
		made1, err := person.Create(ctx, key, body)
		if err != nil {
			t.Fatal(err)
		}
		if err := person.Access(ctx, made1, shared.person.Leaf.RawSubjectPublicKeyInfo, 30); err != nil {
			t.Fatal(err)
		}
		namespace := runs.NamespaceOf(made1.UID)
		p := &place{t: t, folder: t.TempDir(), core: shared, secrets: map[string][]string{}}
		m := made{keeper: &corev1.Pod{}, agent: &corev1.Pod{}, probe: &corev1.Pod{}}
		eventually(t, "the three pods of the run", func() bool {
			for name, into := range map[string]*corev1.Pod{"keeper": m.keeper, "agent": m.agent, "probe": m.probe} {
				if root.Get(ctx, client.ObjectKey{Namespace: namespace, Name: name}, into) != nil || into.Status.PodIP == "" {
					return false
				}
			}
			return true
		})
		var secrets corev1.SecretList
		if err := root.List(ctx, &secrets, client.InNamespace(namespace)); err != nil {
			t.Fatal(err)
		}
		for i := range secrets.Items {
			m.secrets = append(m.secrets, &secrets.Items[i])
		}
		var link corev1.Service
		if err := root.Get(ctx, client.ObjectKey{Namespace: namespace, Name: "keeper"}, &link); err != nil {
			t.Fatal(err)
		}
		m.keeperAt = link.Spec.ClusterIP + ":7443"
		p.stand(&m)
		keepers.Store(made1.UID, m.session)
		var id string
		eventually(t, "a run that is running", func() bool {
			id, _, err = person.Find(ctx, made1)
			return err == nil && id != "" && state(id) == run.Running
		})
		shown := start(t, "aviary-run follow", shared.command("follow", id))
		eventually(t, "the first line of the program", func() bool { return strings.Contains(shown.log.String(), "hello") })
		if url := read(t, p.folder+"/guest.json.cloned"); url != "https://git.example.com/team/app.git" {
			t.Errorf("the machine was asked to clone %q", url)
		}
		return p, id, made1, shown
	}

	// ended plays the kubelet of a keeper that has ended: the operator writes the end into the Run.
	ended := func(p *place, made front.Made, want v1alpha1.RunState) {
		t.Helper()
		if code := p.keeper.ends(); code != 0 {
			t.Errorf("the keeper ended with %d", code)
		}
		message := read(t, p.folder+"/message")
		eventually(t, "the keeper's pod to take its end", func() bool {
			keeper := &corev1.Pod{}
			if root.Get(ctx, client.ObjectKey{Namespace: runs.NamespaceOf(made.UID), Name: "keeper"}, keeper) != nil {
				return false
			}
			keeper.Status.Phase = corev1.PodSucceeded
			for i := range keeper.Status.ContainerStatuses {
				keeper.Status.ContainerStatuses[i].Ready = false
				keeper.Status.ContainerStatuses[i].State = corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{Message: message, FinishedAt: metav1.Now()}}
			}
			return root.Status().Update(ctx, keeper) == nil
		})
		var object v1alpha1.Run
		eventually(t, "a Run that is "+string(want), func() bool {
			return root.Get(ctx, client.ObjectKey{Namespace: "team", Name: made.Name}, &object) == nil && object.Status.State == want
		})
	}

	enough := t.TempDir() + "/enough"
	first, _, one, shown := follow("the-first-run-of-the-test", `echo hello; while [ ! -e `+enough+` ]; do sleep 0.1; done; echo bye; exit 3`)
	if err := os.WriteFile(enough, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if status, said := shown.ends(), shown.log.String(); status != 3 || !strings.Contains(said, "bye") || !strings.Contains(said, "is completed") {
		t.Errorf("follow ended with %d and said: %s", status, said)
	}
	ended(first, one, v1alpha1.StateCompleted)

	second, id, two, shown := follow("the-second-run-of-the-test", `echo hello; exec sleep 600`)
	if out, code := shared.ask("stop", id); code != 0 {
		t.Fatalf("stop ended with %d: %s", code, out)
	}
	if status, said := shown.ends(), shown.log.String(); status == 0 || !strings.Contains(said, "stopped") {
		t.Errorf("follow ended with %d and said: %s", status, said)
	}
	ended(second, two, v1alpha1.StateInterrupted)

	refused.Range(func(line, _ any) bool {
		t.Errorf("the operator's account was refused: %v", line)
		return true
	})
}
