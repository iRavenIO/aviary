package runs

import (
	"bytes"
	"encoding/json"
	"maps"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/keeper"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// fullRun asks for all that the keepers of this version can do.
func fullRun(r *v1alpha1.Run) {
	r.Spec.CreatedBy, r.Spec.Title, r.Spec.PausedStatus = "system:serviceaccount:ci:build", "A build", new(int32(75))
	r.Spec.Labels = map[string]v1alpha1.LabelValue{"team": "a"}
	r.Spec.Program = v1alpha1.Program{Kind: "command", Argv: []v1alpha1.Argument{"make", "-j4"}, CWD: "/workspace/src"}
	r.Spec.Settings = map[string]apiextensionsv1.JSON{
		"run.maxMinutes": {Raw: []byte("90")}, "run.network.mode": {Raw: []byte(`"allowlist"`)}, "run.network.allow": {Raw: []byte(`["example.com"]`)},
	}
}

// keeperReads gives data to the reader of the keeper, as the kubelet would: one folder with the files of the Secret.
func keeperReads(t *testing.T, data map[string][]byte) (keeper.Config, error) {
	t.Helper()
	folder := t.TempDir()
	for name, content := range data {
		if err := os.WriteFile(filepath.Join(folder, name), content, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	f, err := keeper.ReadFile(folder + "/run.json")
	if err != nil {
		return keeper.Config{}, err
	}
	// The pod has the folder at /etc/aviary, and its own address.
	for _, name := range []*string{&f.Link.Certificate, &f.Link.Key, &f.Core.Certificate, &f.Core.Key} {
		*name = filepath.Join(folder, filepath.Base(*name))
	}
	for _, a := range []*string{&f.Link.Listen, &f.Walls.Reports} {
		*a = strings.Replace(strings.Replace(*a, ":7443", ":0", 1), ":7445", ":0", 1)
	}
	f.Session.Listen = strings.Replace(f.Session.Listen, ":8443", ":0", 1)
	f.Folder = folder + "/run"
	cfg, err := f.Config("127.0.0.1")
	if err != nil {
		return cfg, err
	}
	t.Cleanup(func() { _, _ = cfg.Listener.Close(), cfg.Walls.Reports.Close() })
	if cfg.Session != nil {
		t.Cleanup(func() { _ = cfg.Session.Close() })
	}
	// What the keeper opens itself: its walls refuse a target that nobody confirmed lately, New refuses the rest.
	cfg.Walls.Listen = []string{"127.0.0.1:0"}
	k, err := keeper.New(cfg)
	if err != nil {
		return cfg, err
	}
	k.Close()
	return cfg, nil
}

// TestTheKeeperReadsWhatTheOperatorWrites is the contract between the two: the keeper's own reader takes the file.
func TestTheKeeperReadsWhatTheOperatorWrites(t *testing.T) {
	// The keeper looks at the real clock.
	now := time.Now().UTC().Truncate(time.Second)
	c := usual(t, fullRun, func(r *v1alpha1.Run) { r.CreationTimestamp = metav1.Time{Time: now} })
	c.now = now
	c.checked()
	c.running()
	_, own := c.told()
	cfg, err := keeperReads(t, own.Data)
	if err != nil {
		t.Fatal(err)
	}
	status := c.run().Status
	r := cfg.Run
	if r.ID != string(status.ID) || r.State != run.Preparing || r.CreatedBy != (run.Actor{Kind: "key", ID: "system:serviceaccount:ci:build", VouchedBy: "cluster"}) ||
		r.Level != "vm" || r.Title != "A build" || r.Labels["team"] != "a" || !r.CreatedAt.Equal(c.run().CreationTimestamp.Time) || !strings.HasSuffix(agentI, r.Image.Digest) {
		t.Errorf("the keeper drives %+v", r)
	}
	q := cfg.Request
	if !slices.Equal(q.Program.Argv, []string{"make", "-j4"}) || q.Program.Cwd != "/workspace/src" || asJSON(q.Settings) != `{"run.maxMinutes":90,"run.network.allow":["example.com"],"run.network.mode":"allowlist"}` {
		t.Errorf("the keeper is asked for %+v", q)
	}
	if !slices.Contains(cfg.Blocked, netip.MustParsePrefix("10.43.0.0/16")) || !slices.Contains(cfg.Blocked, netip.MustParsePrefix("192.0.2.7/32")) || len(cfg.Walls.Others) != 3 || len(cfg.Walls.Nodes) != 1 {
		t.Errorf("blocked %v, walls %+v", cfg.Blocked, cfg.Walls)
	}
	if cfg.Session == nil {
		t.Error("the keeper takes no call of the core")
	}
	// Machine and keeper know each other, and the keeper knows the probe.
	data := func(name string) map[string][]byte {
		return there[corev1.Secret](c, runNS, there[corev1.Pod](c, runNS, "keeper").Annotations[name]).Data
	}
	pin := func(m map[string][]byte) (p link.Pin) {
		p, err := keeper.ParsePin(pinOf(t, m["tls.crt"], m["tls.key"]))
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	if cfg.Guest != pin(data(agentSecretAnnotation)) || cfg.Walls.Probe != pin(data(probeSecretAnnotation)) || cfg.Guest == cfg.Walls.Probe {
		t.Error("the keeper waits for others than its machine and its probe")
	}

	for name, damage := range map[string]func(f map[string]any){
		"an unknown member":     func(f map[string]any) { f["unheard_of"] = []any{} },
		"an unknown wall":       func(f map[string]any) { f["walls"].(map[string]any)["more"] = 1 },
		"no core":               func(f map[string]any) { delete(f, "core") },
		"a core without a pin":  func(f map[string]any) { delete(f["core"].(map[string]any), "fingerprint") },
		"no blocked ranges":     func(f map[string]any) { delete(f, "blocked") },
		"no pin of the machine": func(f map[string]any) { f["link"].(map[string]any)["guest"] = "" },
		"the pin of the kinds":  func(f map[string]any) { f["link"].(map[string]any)["guest"] = someDigest },
		"no pin of the probe":   func(f map[string]any) { delete(f["walls"].(map[string]any), "probe") },
		"nobody confirmed": func(f map[string]any) {
			delete(f["walls"].(map[string]any)["others"].([]any)[0].(map[string]any), "confirmed_at")
		},
		"confirmed long ago": func(f map[string]any) {
			f["walls"].(map[string]any)["others"].([]any)[0].(map[string]any)["confirmed_at"] = "2020-01-01T00:00:00Z"
		},
		"nothing to prove":        func(f map[string]any) { f["walls"].(map[string]any)["others"] = []any{} },
		"a run that already runs": func(f map[string]any) { f["run"].(map[string]any)["state"] = "running" },
		"a name of the kinds": func(f map[string]any) {
			r := f["request"].(map[string]any)
			r["idleMinutes"] = 5
		},
		"no program": func(f map[string]any) { delete(f["request"].(map[string]any), "program") },
		"no limit":   func(f map[string]any) { f["log_bytes"] = 0 },
	} {
		var f map[string]any
		if err := json.Unmarshal(own.Data["run.json"], &f); err != nil {
			t.Fatal(err)
		}
		damage(f)
		data := maps.Clone(own.Data)
		data["run.json"] = []byte(asJSON(f))
		if _, err := keeperReads(t, data); err == nil {
			t.Errorf("%s: the keeper takes it", name)
		}
	}
	for name, change := range map[string]func(map[string][]byte){
		"half a file":          func(m map[string][]byte) { m["run.json"] = m["run.json"][:len(m["run.json"])/2] },
		"something behind":     func(m map[string][]byte) { m["run.json"] = append(slices.Clone(m["run.json"]), '1') },
		"the key of another":   func(m map[string][]byte) { m["tls.key"] = data(agentSecretAnnotation)["tls.key"] },
		"no key of the keeper": func(m map[string][]byte) { delete(m, "tls.key") },
		"no key for the core":  func(m map[string][]byte) { delete(m, "core.key") },
		"the core's key mixed": func(m map[string][]byte) { m["core.key"] = m["tls.key"] },
	} {
		data := maps.Clone(own.Data)
		change(data)
		if _, err := keeperReads(t, data); err == nil {
			t.Errorf("%s: the keeper takes it", name)
		}
	}
}

// What the cluster's policy brings stands in the file in the keeper's own form, and nothing else is taken there.
func TestTheKeeperReadsTheGuardsOfTheCluster(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	c := usual(t, fullRun, func(r *v1alpha1.Run) {
		r.CreationTimestamp = metav1.Time{Time: now}
		r.Spec.Settings["run.network.allow"] = apiextensionsv1.JSON{Raw: []byte(`["git.example.com"]`)}
	})
	c.now = now
	c.checked()
	p := there[v1alpha1.ClusterPolicy](c, "", "aviary")
	p.Spec.Policy = &v1alpha1.PolicyDocument{Document: "schema: 1", SHA384: someDigest}
	p.Spec.GuardExceptions = []v1alpha1.GuardException{{Host: "git.example.com", Port: 3000, Reason: "our forge"}}
	p.Spec.SharedNode = true
	if err := c.raw.Update(ctx, p); err != nil {
		t.Fatal(err)
	}
	c.running()
	_, own := c.told()
	cfg, err := keeperReads(t, own.Data)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.ClusterPolicy == nil || len(cfg.Exceptions) != 1 || cfg.Exceptions[0].Port != 3000 || !cfg.SharedNode || cfg.CoreHost != "core.aviary-system.svc" ||
		!slices.Contains(cfg.Closed, netip.MustParsePrefix("192.0.2.7/32")) || slices.Contains(cfg.Closed, netip.MustParsePrefix("10.43.0.0/16")) {
		t.Errorf("%+v %+v closed %v", cfg.ClusterPolicy, cfg.Exceptions, cfg.Closed)
	}
	for name, damage := range map[string]func(f map[string]any){
		"an unknown member of an exception": func(f map[string]any) { f["guard_exceptions"].([]any)[0].(map[string]any)["more"] = 1 },
		"an unknown member of the document": func(f map[string]any) { f["cluster_policy"].(map[string]any)["more"] = 1 },
		"nothing stays closed":              func(f map[string]any) { delete(f, "closed") },
		"an exception for a kubelet":        func(f map[string]any) { f["guard_exceptions"].([]any)[0].(map[string]any)["port"] = 10250 },
	} {
		var f map[string]any
		if err := json.Unmarshal(own.Data["run.json"], &f); err != nil {
			t.Fatal(err)
		}
		damage(f)
		data := maps.Clone(own.Data)
		data["run.json"] = []byte(asJSON(f))
		if _, err := keeperReads(t, data); err == nil {
			t.Errorf("%s: the keeper takes it", name)
		}
	}
}

// Each end that go/run knows is read as the same end.
func TestTheEndsOfTheKeeper(t *testing.T) {
	status := 7
	for reason, state := range stateOf {
		for _, log := range []string{"whole", "broken"} {
			m := map[string]any{"state": run.State(state), "end": &run.End{Reason: run.EndReason(reason), ExitStatus: &status, Signal: "SIGKILL"}, "log": log}
			if state == v1alpha1.StateFailed {
				m["failure"] = "start_failed"
			}
			out, err := readMessage(asJSON(m), 0)
			if err != nil || out.Reason != reason || *out.ExitStatus != 7 || out.Signal != "SIGKILL" || out.broken != (log == "broken") {
				t.Errorf("%s: %v %+v", reason, err, out)
			}
		}
	}
}

// TestTheRulesOfDeployPod holds what the operator makes to the rules of deploy/pod/check.py. The rules themselves run, so
// there is no second copy of them. Nothing is read as YAML here, so its reader is not needed.
func TestTheRulesOfDeployPod(t *testing.T) {
	c := usual(t, fullRun)
	c.r.Config.Ranges = append(c.r.Config.Ranges, netip.MustParsePrefix("10.42.0.0/16"))
	c.running()
	file, _ := c.told()
	file.Link.Key = "" // a path, and nothing the rules read
	objects := []any{}
	add := func(kind string, o client.Object) {
		var m map[string]any
		if err := json.Unmarshal([]byte(asJSON(o)), &m); err != nil {
			t.Fatal(err)
		}
		m["kind"] = kind
		objects = append(objects, m)
	}
	add("Namespace", there[corev1.Namespace](c, "", runNS))
	var pods corev1.PodList
	var rules networkingv1.NetworkPolicyList
	for _, l := range []client.ObjectList{&pods, &rules} {
		if err := c.raw.List(ctx, l, client.InNamespace(runNS)); err != nil {
			t.Fatal(err)
		}
	}
	for i := range pods.Items {
		add("Pod", &pods.Items[i])
	}
	for i := range rules.Items {
		add("NetworkPolicy", &rules.Items[i])
	}
	check := func(damage string) string {
		script := `import json, sys, types
sys.modules["yaml"] = types.ModuleType("yaml")
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import check
objects, run = json.load(sys.stdin)
pod = lambda name: check.named(objects, "Pod", name)["spec"]
exec(sys.argv[2])
print("\n".join(check.check(objects, run)))`
		cmd := exec.Command("python3", "-c", script, "../../../deploy/pod", damage)
		cmd.Stdin = strings.NewReader(asJSON([]any{objects, file}))
		var out, errs bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &errs
		if err := cmd.Run(); err != nil {
			t.Fatalf("the rules did not run: %v %s", err, errs.String())
		}
		return strings.TrimSpace(out.String())
	}
	if faults := check("pass"); faults != "" {
		t.Errorf("the pods of the operator break the rules of deploy/pod:\n%s", faults)
	}
	// The rules look at these objects, not past them.
	for _, damage := range []string{
		`pod("keeper")["automountServiceAccountToken"] = True`, `pod("agent")["hostNetwork"] = True`,
		`pod("keeper")["containers"][3]["volumeMounts"].append({"name": "run", "mountPath": "/x", "readOnly": True})`,
		`run["helpers"]["users"]["proxy"] = 0`, `objects.pop()`,
	} {
		if check(damage) == "" {
			t.Errorf("not found: %s", damage)
		}
	}
}
