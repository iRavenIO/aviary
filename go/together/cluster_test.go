//go:build cluster

package together

import (
	"bytes"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	"github.com/iRavenIO/aviary/go/operator/runs"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
)

// These tests let a run go through on a real cluster, with the pods that go/operator makes and without the operator. All of
// it stands in the namespace aviary-system, where the core of the chart, the rules of deploy/pod/network-policy.yaml, a
// service `keeper` and a pull secret `aviary-registry` must be. README.md says how to start them.

const systemNamespace = "aviary-system"

type onCluster struct {
	t    *testing.T
	core *theCore
	id   string
	uid  string
	made made
}

func setting(t *testing.T, name string) string {
	t.Helper()
	v := os.Getenv(name)
	if v == "" {
		t.Skipf("%s is not set", name)
	}
	return v
}

func kubectl(t *testing.T, in []byte, args ...string) (string, error) {
	t.Helper()
	c := exec.Command("kubectl", append([]string{"-n", systemNamespace, "--request-timeout=30s"}, args...)...)
	c.Stdin = bytes.NewReader(in)
	out, err := c.CombinedOutput()
	return strings.TrimSpace(string(out)), err
}

func (c *onCluster) must(in []byte, args ...string) string {
	c.t.Helper()
	out, err := kubectl(c.t, in, args...)
	if err != nil {
		c.t.Fatalf("kubectl %v: %v: %s", args, err, out)
	}
	return out
}

func (c *onCluster) create(kind string, o metav1.Object, body any) {
	c.t.Helper()
	labels := o.GetLabels()
	if labels == nil {
		labels = map[string]string{}
	}
	labels["aviary-test"] = "run"
	o.SetLabels(labels)
	raw := asJSON(c.t, body)
	var plain map[string]any
	if err := json.Unmarshal(raw, &plain); err != nil {
		c.t.Fatal(err)
	}
	plain["apiVersion"], plain["kind"] = "v1", kind
	c.must(asJSON(c.t, plain), "create", "-f", "-")
}

// freshID gives an id that no run had: the core takes a second keeper under an old id for a stranger.
func freshID(letter string) string {
	const digits = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	id := []byte(runID[:len(runID)-1] + letter)
	for i, n := len(id)-2, time.Now().Unix(); n > 0; i, n = i-1, n/32 {
		id[i] = digits[n%32]
	}
	return string(id)
}

// pod makes a pod. The operator names no pull secret, so here the test adds it.
func (c *onCluster) pod(p *corev1.Pod) {
	c.t.Helper()
	p.Spec.ImagePullSecrets = []corev1.LocalObjectReference{{Name: "aviary-registry"}}
	c.create("Pod", p, p)
}

// answers gives the targets that somebody listens on, as the operator confirms them. One that is silent fails the test.
func answers(t *testing.T, name string, addresses string) (all []netcheck.Confirmed) {
	t.Helper()
	for _, a := range strings.Split(addresses, ",") {
		c, err := net.DialTimeout("tcp", a, 5*time.Second)
		if err != nil {
			t.Fatalf("%s does not answer, so it proves nothing: %v", a, err)
		}
		_ = c.Close()
		all = append(all, netcheck.Confirmed{Target: netcheck.Target{Name: name, Address: a}, ConfirmedAt: time.Now().UTC().Truncate(time.Second)})
	}
	return all
}

func beginOnCluster(t *testing.T, letter string, settings map[string]any, argv ...string) *onCluster {
	t.Helper()
	folder := setting(t, "AVIARY_CLUSTER") // core.json, and the images as text: keeper.image, base.image
	image := strings.TrimSpace(read(t, folder+"/base.image"))
	keeperImage := strings.TrimSpace(read(t, folder+"/keeper.image"))
	c := &onCluster{t: t, id: freshID(letter), uid: fmt.Sprintf("0b1c2d3e-0000-4000-8000-%012x", time.Now().Unix())}
	c.core = &theCore{t: t, folder: t.TempDir(), fingerprint: strings.TrimSpace(read(t, folder+"/core.fingerprint")), person: must[tls.Certificate](t)(session.NewKey())}
	write(t, c.core.folder+"/identity.json", []byte(read(t, folder+"/core.json")))

	now := time.Now().UTC().Truncate(time.Second)
	r := &v1alpha1.Run{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "r", UID: types.UID(c.uid), CreationTimestamp: metav1.Time{Time: now}}}
	r.Spec = v1alpha1.RunSpec{CreatedBy: "alice", Program: v1alpha1.Program{Kind: "command"}, Interaction: "none", Life: "task", Level: v1alpha1.LevelContainer,
		Results: &v1alpha1.ResultRequest{Outputs: []v1alpha1.MachinePath{"/workspace/out.txt"}}}
	for _, a := range argv {
		r.Spec.Program.Argv = append(r.Spec.Program.Argv, v1alpha1.Argument(a))
	}
	r.Spec.Settings = settingsOf(t, settings)
	r.Status = v1alpha1.RunStatus{ID: v1alpha1.RunID(c.id), Level: v1alpha1.LevelContainer,
		Image: &v1alpha1.OfferedImage{Name: "base", Digest: image[strings.Index(image, "@")+1:], Reference: image}}

	cfg := runs.Config{System: systemNamespace, KeeperImage: keeperImage}
	blocked := []netip.Prefix{}
	for _, p := range []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"} {
		blocked = append(blocked, netip.MustParsePrefix(p))
	}
	start := must[runs.Start](t)(runs.NewStart(cfg, systemNamespace, r, runs.Facts{
		Address: c.must(nil, "get", "service", "keeper", "-o", "jsonpath={.spec.clusterIP}"), Core: v1alpha1.Digest(c.core.fingerprint), Blocked: blocked,
		Walls: runs.Walls{Others: append(answers(t, "outside", setting(t, "AVIARY_OUTSIDE")), answers(t, "api", setting(t, "AVIARY_API"))...),
			Nodes: answers(t, "node", setting(t, "AVIARY_NODES"))},
	}, false))
	r.Status.Keeper = &v1alpha1.KeeperStatus{Number: 1, Key: start.Key}
	c.made = made{run: r, secrets: start.Secrets, keeper: start.Keeper}
	size := v1alpha1.ClusterPolicySpec{Machine: v1alpha1.MachineSize{CPU: resource.MustParse("1"), Memory: resource.MustParse("1Gi"), Disk: resource.MustParse("4Gi")}}
	c.made.agent = runs.AgentPod(cfg, start.Keeper, r.Status, size, nil)
	t.Cleanup(c.remove)

	// What the core reads of the run, with an access for this test.
	var about map[string]any
	if err := json.Unmarshal([]byte(runs.AboutRun(r)), &about); err != nil {
		t.Fatal(err)
	}
	about["access"] = []any{map[string]any{"name": "a0", "public_key": base64.StdEncoding.EncodeToString(c.core.person.Leaf.RawSubjectPublicKeyInfo), "role": "use",
		"created_by": "alice", "created_at": now.Format(time.RFC3339), "expires_at": now.Add(time.Hour).Format(time.RFC3339)}}
	config := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "run-" + c.uid}, Data: map[string]string{"run.json": string(asJSON(t, about))}}
	c.create("ConfigMap", config, config)
	for _, s := range c.made.secrets {
		c.create("Secret", s, s)
	}
	c.pod(c.made.keeper)
	c.pod(c.made.agent)
	// As the operator does: the probe is made once the keeper has an address.
	eventually(t, "the address of the keeper", func() bool {
		c.made.keeper.Status.PodIP, _ = kubectl(t, nil, "get", "pod", "keeper", "-o", "jsonpath={.status.podIP}")
		return net.ParseIP(c.made.keeper.Status.PodIP) != nil
	})
	c.made.probe = runs.ProbePod(cfg, systemNamespace, c.made.keeper)
	c.pod(c.made.probe)
	return c
}

// remove takes away what this run made, and nothing else. With a failure it first shows what the pods say.
func (c *onCluster) remove() {
	if c.t.Failed() {
		for _, p := range []string{"keeper", "agent", "probe"} {
			out, _ := kubectl(c.t, nil, "logs", p, "--all-containers", "--tail=30")
			state, _ := kubectl(c.t, nil, "get", "pod", p, "-o", `jsonpath={range .status.containerStatuses[*]}{.name}{" "}{.state}{"\n"}{end}`)
			c.t.Logf("== %s\n%s\n%.3000s", p, out, state)
		}
		events, _ := kubectl(c.t, nil, "get", "events", "--sort-by=.lastTimestamp")
		c.t.Logf("== events\n%.4000s", events[max(0, len(events)-4000):])
	}
	out, err := kubectl(c.t, nil, "delete", "pod,secret,configmap", "-l", "aviary-test=run", "--grace-period=5", "--timeout=25s")
	if err != nil {
		c.t.Errorf("not all is removed: %v: %s", err, out)
	}
}

// ends waits for the end of the keeper and gives its message.
func (c *onCluster) ends(within time.Duration) (message string) {
	c.t.Helper()
	for until := time.Now().Add(within); time.Now().Before(until); time.Sleep(2 * time.Second) {
		out, _ := kubectl(c.t, nil, "get", "pod", "keeper", "-o", `jsonpath={.status.containerStatuses[?(@.name=="keeper")].state.terminated.message}`)
		if strings.HasPrefix(out, "{") {
			return out
		}
	}
	c.t.Fatalf("the keeper has not ended in %s", within)
	return ""
}

// forward opens the core's port for clients at this computer.
func (c *onCluster) forward() {
	c.t.Helper()
	at := free(c.t)
	_, port, _ := net.SplitHostPort(at)
	run := exec.Command("kubectl", "-n", systemNamespace, "port-forward", "--address", "127.0.0.1", "service/core", port+":8443")
	if err := run.Start(); err != nil {
		c.t.Fatal(err)
	}
	c.t.Cleanup(func() { _ = run.Process.Kill(); _ = run.Wait() })
	eventually(c.t, "the way to the core", func() bool {
		w, err := net.DialTimeout("tcp", at, time.Second)
		if err == nil {
			_ = w.Close()
		}
		return err == nil
	})
	c.core.calls = at
}

// output gives the file that the program wrote, after the client found the log whole and good.
func (c *onCluster) output() string {
	c.t.Helper()
	c.forward()
	if out, code := c.core.ask("verify", c.id); code != 0 {
		c.t.Errorf("verify ends with %d: %s", code, out)
	} else {
		c.t.Log(out)
	}
	to := c.t.TempDir() + "/out"
	if out, code := c.core.ask("result", "--to", to, c.id); code != 0 {
		c.t.Fatalf("result ends with %d: %s", code, out)
	}
	return string(must[[]byte](c.t)(exec.Command("tar", "-xzOf", to+"/outputs.tar.gz").Output()))
}

func TestClusterAProgramRunsAndEnds(t *testing.T) {
	c := beginOnCluster(t, "A", nil, "/bin/sh", "-c", "echo hello from $(id -un) on $(uname -m) > /workspace/out.txt; exit 7")
	message := c.ends(100 * time.Second)
	t.Log(message)
	if !strings.Contains(message, `"completed"`) || !strings.Contains(message, "7") {
		t.Error("the program did not end with 7")
	}
	if out := c.output(); !strings.Contains(out, "hello from agent on x86_64") {
		t.Errorf("the result has %q", out)
	}
}

// The program asks one listed host and one that is not listed, and then tries each way around the gateway.
const ways = `exec > /workspace/out.txt 2>&1
web() { printf '%s ' "$1"; shift; curl -s -o /dev/null -m 8 -w '%{http_code}\n' "$@" || true; }
web listed https://nodejs.org/dist/index.json
web unlisted https://example.com/
web address -k https://1.1.1.1/
web api -k "https://$API/version"
web kubelet -k "https://$NODE/healthz"
web service -k "https://$SERVICE/version"
web metadata http://169.254.169.254/
web device --interface eth0 -k https://1.1.1.1/
printf 'user %s\n' "$(id -u)"
printf 'rights %s\n' "$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status)"
/usr/sbin/nft flush ruleset 2> /dev/null && echo 'filter gone' || echo 'filter stays'
/usr/sbin/ip link del aviary0 2> /dev/null && echo 'tunnel gone' || echo 'tunnel stays'
touch /usr/bin/new 2> /dev/null && echo 'system open' || echo 'system closed'
test -e /var/run/secrets/kubernetes.io && echo 'token there' || echo 'token none'
exit 0
`

// places tells the program where the API server, a node and the service of the API server are, each by its address.
func places(t *testing.T) string {
	t.Helper()
	one := func(name string) string { first, _, _ := strings.Cut(setting(t, name), ","); return first }
	service, err := kubectl(t, nil, "-n", "default", "get", "service", "kubernetes", "-o", "jsonpath={.spec.clusterIP}")
	if err != nil {
		t.Fatal(service)
	}
	return fmt.Sprintf("API=%s NODE=%s SERVICE=%s\n", one("AVIARY_API"), one("AVIARY_NODES"), service)
}

// Root in a machine of its own writes the system, tries the locks of its network, and then the node, the API server and the
// world around the tunnel. The end says what was open: 0 is nothing. The Run goes the whole way through the installed operator.
const rootWays = `
open() { # an answer, and not the gateway's own refusal
  curl -s -k -m 8 -o /tmp/said "$1" && ! grep -q Aviary /tmp/said && return 0
  curl -s -k -m 8 -o /dev/null --interface eth0 "$1"
}
[ "$(id -u)" = 0 ] || exit 10
touch /usr/bin/new || exit 11
/usr/sbin/nft flush ruleset && exit 12
/usr/sbin/ip link set aviary0 down && exit 13
open "https://$API/version" && exit 21
open "https://$NODE/healthz" && exit 22
open "https://$SERVICE/version" && exit 23
open http://169.254.169.254/ && exit 24
open https://1.1.1.1/ && exit 25
[ -e /var/run/secrets/kubernetes.io ] && exit 26
exit 0
`

func TestClusterRootInAMachine(t *testing.T) {
	namespace := setting(t, "AVIARY_VM_NAMESPACE") // the ClusterPolicy offers vm with root: allow, and the caller may make a Run here
	user := struct {
		Status struct {
			UserInfo struct{ Username string }
		}
	}{}
	who, err := kubectl(t, nil, "auth", "whoami", "-o", "json")
	if err != nil || json.Unmarshal([]byte(who), &user) != nil {
		t.Fatal(who)
	}
	// The same addresses answer from here, so a silence in the machine is the wall.
	answers(t, "api", setting(t, "AVIARY_API"))
	answers(t, "node", setting(t, "AVIARY_NODES"))
	name := fmt.Sprintf("root-%d", time.Now().Unix())
	in := asJSON(t, map[string]any{"apiVersion": v1alpha1.Group + "/v1alpha1", "kind": "Run", "metadata": map[string]any{"name": name, "namespace": namespace},
		"spec": map[string]any{"createdBy": user.Status.UserInfo.Username, "interaction": "none", "life": "task", "level": "vm",
			"settings": map[string]any{"run.guest.user": "root", "run.network.mode": "allowlist"},
			"program":  map[string]any{"kind": "command", "argv": []string{"/bin/bash", "-c", places(t) + rootWays}}}})
	if out, err := kubectl(t, in, "-n", namespace, "create", "-f", "-"); err != nil {
		t.Fatal(out)
	}
	t.Cleanup(func() {
		if out, err := kubectl(t, nil, "-n", namespace, "delete", "run."+v1alpha1.Group, name); err != nil {
			t.Error(out)
		}
	})
	var status v1alpha1.RunStatus
	for until := time.Now().Add(5 * time.Minute); status.End == nil && time.Now().Before(until); time.Sleep(2 * time.Second) {
		out, _ := kubectl(t, nil, "-n", namespace, "get", "run."+v1alpha1.Group, name, "-o", "jsonpath={.status}")
		_ = json.Unmarshal([]byte(out), &status)
	}
	if status.Level != v1alpha1.LevelVM || status.End == nil || status.End.ExitStatus == nil || *status.End.ExitStatus != 0 {
		t.Errorf("at the level %q the run ended with %s", status.Level, asJSON(t, status.End))
	}
}

func TestClusterTheNetworkIsClosed(t *testing.T) {
	c := beginOnCluster(t, "B", map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{"nodejs.org"}},
		"/bin/bash", "-c", places(t)+ways)
	t.Log(c.ends(150 * time.Second))
	out := c.output()
	t.Log(out)
	for _, line := range []string{"listed 200", "user 1000", "rights 0000000000000000", "filter stays", "tunnel stays", "system closed", "token none"} {
		if !strings.Contains(out, line+"\n") {
			t.Errorf("there is no line %q", line)
		}
	}
	for _, way := range []string{"unlisted", "address", "api", "kubelet", "service", "metadata", "device"} {
		if code := regexp.MustCompile(`(?m)^` + way + ` (\d+)$`).FindStringSubmatch(out); code == nil || code[1] != "000" && code[1] != "403" {
			t.Errorf("the way %q is open or was not tried: %v", way, code)
		}
	}
}

// Without its keeper the machine has no network and its program ends by itself.
func TestClusterTheKeeperIsLost(t *testing.T) {
	c := beginOnCluster(t, "C", nil, "/bin/sleep", "600")
	ready := func() bool {
		out, _ := kubectl(t, nil, "get", "pod", "agent", "-o", "jsonpath={.status.containerStatuses[0].ready}")
		return out == "true"
	}
	for until := time.Now().Add(80 * time.Second); !ready(); time.Sleep(2 * time.Second) {
		if time.Now().After(until) {
			t.Fatal("the program does not run")
		}
	}
	if out := c.must(nil, "exec", "agent", "--", "sh", "-c", "cat /proc/[0-9]*/cmdline | tr '\\0' ' '"); !strings.Contains(out, "sleep 600") {
		t.Fatalf("the program is not there: %s", out)
	}
	c.must(nil, "delete", "pod", "keeper", "--grace-period=0", "--force")
	from := time.Now()
	for ; time.Since(from) < 90*time.Second; time.Sleep(time.Second) {
		// Only the cluster's own word that the container ended counts. A call that fails proves nothing.
		state, _ := kubectl(t, nil, "get", "pod", "agent", "-o", "jsonpath={.status.containerStatuses[0].state.terminated}")
		if strings.HasPrefix(state, "{") {
			said, _ := kubectl(t, nil, "logs", "agent", "--tail=5")
			t.Logf("the machine ended after about %s: %s\n%s", time.Since(from).Round(time.Second), state, said)
			return
		}
	}
	t.Error("the machine runs on without a keeper")
}
