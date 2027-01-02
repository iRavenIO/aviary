package together

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	aviary "github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core/front"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	"github.com/iRavenIO/aviary/go/operator/runs"
	"github.com/iRavenIO/aviary/go/record"
	corev1 "k8s.io/api/core/v1"
	discoveryv1 "k8s.io/api/discovery/v1"
	networkingv1 "k8s.io/api/networking/v1"
	nodev1 "k8s.io/api/node/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	k8sruntime "k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"
)

const (
	givenName   = "AVIARY_TEST_GIVEN"
	sealingName = "AVIARY_TEST_SEALING"
	otherListed = "api.anthropic.com" // a second allowed host, which has no secret
	plainBody   = "nothing of a secret"
	team        = "team"
	serviceIP   = "10.43.0.77"
)

// injectorWithGiven is the real av-injector with two files of testdata in the place of two of its own: the server
// behind it records what it got, and the values are read where there is no pod.
func injectorWithGiven(t *testing.T) string {
	t.Helper()
	at, err := buildGiven()
	if err != nil {
		t.Fatal(err)
	}
	return at
}

var buildGiven = sync.OnceValues(func() (string, error) {
	folder, err := build()
	if err != nil {
		return "", err
	}
	replace := map[string]string{}
	for of, with := range map[string]string{"../../gateway/cmd/av-injector/upstream_standin.go": "testdata/upstream.go", "../../gateway/internal/standin/handler.go": "testdata/handler.go"} {
		from, err := filepath.Abs(of)
		if err != nil {
			return "", err
		}
		if replace[from], err = filepath.Abs(with); err != nil {
			return "", err
		}
	}
	overlay, err := json.Marshal(map[string]any{"Replace": replace})
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(folder, "overlay.json"), overlay, 0o600); err != nil {
		return "", err
	}
	out := filepath.Join(folder, "av-injector-given")
	c := exec.Command("go", "build", "-tags", "aviary_standin", "-overlay", filepath.Join(folder, "overlay.json"), "-o", out, "./cmd/av-injector")
	c.Dir, c.Env = "../../gateway", append(os.Environ(), "GOWORK=off", "CGO_ENABLED=0")
	if said, err := c.CombinedOutput(); err != nil {
		return "", fmt.Errorf("av-injector: %w: %s", err, said)
	}
	return out, nil
})

// theCluster stands for the API server: the client writes to it, and the operator's own loop works on it.
type theCluster struct {
	t        *testing.T
	raw      client.WithWatch
	operator *runs.Runs
	read     int    // how often the operator asked for a Secret of the team
	request  string // the digest of the request of the run
}

func newCluster(t *testing.T, core *theCore, secrets v1alpha1.SecretsMode) *theCluster {
	t.Helper()
	scheme := must[*k8sruntime.Scheme](t)(runs.Scheme())
	var identity struct {
		Keys []struct{ Alg, Public_key string } //nolint:revive // the member of the file
	}
	if err := json.Unmarshal([]byte(read(t, core.folder+"/identity.json")), &identity); err != nil {
		t.Fatal(err)
	}
	var keys []map[string]string
	for _, k := range identity.Keys {
		raw := must[[]byte](t)(base64.StdEncoding.DecodeString(k.Public_key))
		keys = append(keys, map[string]string{"alg": strings.ToUpper(k.Alg), "key_id": must[record.PublicKey](t)(record.NewPublicKey(k.Alg, raw)).ID()})
	}
	const system = "aviary-system"
	now := metav1.Now()
	port := int32(6443)
	c := &theCluster{t: t}
	c.raw = fake.NewClientBuilder().WithScheme(scheme).WithStatusSubresource(&v1alpha1.Run{}, &v1alpha1.ClusterPolicy{}, &corev1.Pod{}).WithObjects(
		&v1alpha1.ClusterPolicy{ObjectMeta: metav1.ObjectMeta{Name: v1alpha1.ClusterPolicyName}, Spec: v1alpha1.ClusterPolicySpec{
			Levels:  []v1alpha1.OfferedLevel{{Name: v1alpha1.LevelContainer}},
			Images:  []v1alpha1.ImageOffer{{Name: "base", Reference: podImage, For: []v1alpha1.ProgramName{"command"}, Architectures: []v1alpha1.Architecture{"amd64"}}},
			Readers: []v1alpha1.Reader{"auditor"}, OutsideTarget: "198.51.100.7:443", Secrets: secrets,
		}},
		&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "core-keys"}, Data: map[string]string{"keys.json": string(asJSON(t, keys)), "mark.json": "{}"}},
		&nodev1.RuntimeClass{ObjectMeta: metav1.ObjectMeta{Name: "kata"}, Handler: "kata"},
		&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "n1"}, Spec: corev1.NodeSpec{PodCIDR: "10.42.1.0/24", PodCIDRs: []string{"10.42.1.0/24"}},
			Status: corev1.NodeStatus{NodeInfo: corev1.NodeSystemInfo{KernelVersion: "6.1.0", BootID: "boot-n1", Architecture: "amd64"},
				Allocatable: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("8"), corev1.ResourceMemory: resource.MustParse("16Gi")},
				Conditions:  []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}},
				Addresses:   []corev1.NodeAddress{{Type: corev1.NodeInternalIP, Address: "192.0.2.7"}, {Type: corev1.NodeHostName, Address: "n1"}}}},
		&discoveryv1.EndpointSlice{ObjectMeta: metav1.ObjectMeta{Namespace: "default", Name: "kubernetes"},
			Endpoints: []discoveryv1.Endpoint{{Addresses: []string{"192.0.2.10"}}}, Ports: []discoveryv1.EndpointPort{{Port: &port}}},
		&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "core-0", Labels: map[string]string{runs.PartLabel: runs.PartCore}},
			Status: corev1.PodStatus{Phase: corev1.PodRunning, PodIP: "10.42.0.9"}},
	).Build()

	held := interceptor.NewClient(c.raw, interceptor.Funcs{
		Get: func(ctx context.Context, w client.WithWatch, key client.ObjectKey, o client.Object, opts ...client.GetOption) error {
			if _, is := o.(*corev1.Secret); is && key.Namespace == team {
				c.read++
			}
			return w.Get(ctx, key, o, opts...)
		},
		Create: func(ctx context.Context, w client.WithWatch, o client.Object, opts ...client.CreateOption) error {
			o.SetCreationTimestamp(now)
			return w.Create(ctx, o, opts...)
		},
		// Two things that an API server does and the fake one does not.
		Apply: func(ctx context.Context, w client.WithWatch, a k8sruntime.ApplyConfiguration, opts ...client.ApplyOption) error {
			var made struct {
				Kind     string
				Metadata struct{ Name, Namespace string }
			}
			data := asJSON(t, a)
			if err := json.Unmarshal(data, &made); err != nil {
				return err
			}
			at := client.ObjectKey{Namespace: made.Metadata.Namespace, Name: made.Metadata.Name}
			if made.Kind == "NetworkPolicy" { // the fake client refuses its own form of this kind
				want := &networkingv1.NetworkPolicy{}
				if err := json.Unmarshal(data, want); err != nil {
					return err
				}
				if err := w.Get(ctx, at, &networkingv1.NetworkPolicy{}); err == nil {
					return nil
				}
				return w.Create(ctx, want)
			}
			if err := w.Apply(ctx, a, opts...); err != nil || made.Kind != "Service" {
				return err
			}
			s := &corev1.Service{}
			if err := w.Get(ctx, at, s); err != nil || s.Spec.ClusterIP != "" {
				return err
			}
			s.Spec.ClusterIP = serviceIP
			return w.Update(ctx, s)
		},
	})
	c.operator = &runs.Runs{
		Client: held, Live: held, Now: func() time.Time { return time.Now().UTC() },
		Version: func(context.Context) (string, error) { return "v1.33.0", nil },
		Holds:   func(context.Context) (time.Time, error) { return time.Now().Add(-time.Hour), nil },
		Confirm: func(_ context.Context, asked []netcheck.Target) (out []netcheck.Confirmed) {
			for _, a := range asked {
				out = append(out, netcheck.Confirmed{Target: a, ConfirmedAt: time.Now().UTC()})
			}
			return out
		},
		Config: runs.Config{System: system, KeeperImage: podImage, APITarget: "10.43.0.1:443", MaxRuns: 2,
			Ranges:    []netip.Prefix{netip.MustParsePrefix("10.43.0.0/16")},
			APIServer: []netip.Prefix{netip.MustParsePrefix("192.0.2.10/32"), netip.MustParsePrefix("10.43.0.1/32")}},
	}
	return c
}

// Do is the API server as the client's front asks it.
func (c *theCluster) Do(ctx context.Context, method, path string, body []byte) (int, []byte, error) {
	switch {
	case method == http.MethodPost && strings.HasSuffix(path, "/selfsubjectreviews"):
		return 201, []byte(`{"status":{"userInfo":{"username":"alice"}}}`), nil
	case method == http.MethodPost && path == "/api/v1/namespaces/"+team+"/secrets":
		s := &corev1.Secret{}
		if err := json.Unmarshal(body, s); err != nil {
			return 0, nil, err
		}
		s.Namespace = team
		return 201, []byte(`{}`), c.raw.Create(ctx, s)
	case method == http.MethodPost && strings.HasPrefix(path, "/apis/aviary.iraven.io/v1alpha1/namespaces/"+team+"/runs"):
		r := &v1alpha1.Run{}
		if err := json.Unmarshal(body, r); err != nil {
			return 0, nil, err
		}
		r.Namespace, r.UID, r.CreationTimestamp = team, runUID, metav1.Now()
		if err := c.raw.Create(ctx, r); err != nil {
			return 0, nil, err
		}
		// The id that the other parts of these tests know.
		r.Status.ID, r.Status.State = runID, v1alpha1.StatePreparing
		if err := c.raw.Status().Update(ctx, r); err != nil {
			return 0, nil, err
		}
		answer, err := json.Marshal(r)
		return 201, answer, err
	}
	return 404, []byte(`{}`), nil
}

// ask gives the key to the cluster and asks for a run with it, as a client does, and lets the operator work.
func (c *theCluster) ask(key []byte, argv ...string) (name string) {
	c.t.Helper()
	as := front.Front{API: c, Namespace: team}
	if err := as.SetSecret(context.Background(), "token", listed, key); err != nil {
		c.t.Fatal("the key was not stored") // the error is not printed: a fault could put the value in it
	}
	return c.askWith(map[string]any{"kubernetes_secret": map[string]any{"name": "token", "key": "value"}}, argv...)
}

// askWith asks for a run whose key comes from source. Without one the run waits for a sealed value.
func (c *theCluster) askWith(source map[string]any, argv ...string) (name string) {
	c.t.Helper()
	as := front.Front{API: c, Namespace: team}
	secret := map[string]any{"name": "token", "use": map[string]any{"hosts": []string{listed}, "header": "authorization", "format": "Bearer {secret}", "variable": "TOKEN"}}
	if source != nil {
		secret["source"] = source
	}
	made, err := as.Create(context.Background(), "key-of-the-test-0001", asJSON(c.t, map[string]any{
		"program": map[string]any{"kind": "command", "argv": argv}, "interaction": "none", "life": "task", "level": "container",
		"settings": map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed, otherListed}},
		"secrets":  []any{secret},
	}))
	if err != nil {
		c.t.Fatal(err)
	}
	c.request = made.Request
	c.work(made.Name)
	return made.Name
}

func (c *theCluster) work(name string) {
	c.t.Helper()
	for range 4 {
		if _, err := c.operator.Reconcile(context.Background(), ctrl.Request{NamespacedName: types.NamespacedName{Namespace: team, Name: name}}); err != nil {
			c.t.Fatal(err)
		}
	}
}

func (c *theCluster) run(name string) *v1alpha1.Run {
	c.t.Helper()
	r := &v1alpha1.Run{}
	if err := c.raw.Get(context.Background(), client.ObjectKey{Namespace: team, Name: name}, r); err != nil {
		c.t.Fatal(err)
	}
	return r
}

// objects is everything on the cluster but the Secrets that hold the key by right, whose names it gives.
func (c *theCluster) objects(key string) (text []byte, holding []string) {
	c.t.Helper()
	for _, list := range []client.ObjectList{&v1alpha1.RunList{}, &v1alpha1.RunAccessList{}, &v1alpha1.ClusterPolicyList{}, &corev1.NamespaceList{},
		&corev1.PodList{}, &corev1.ConfigMapList{}, &corev1.ServiceList{}, &networkingv1.NetworkPolicyList{}, &corev1.EventList{}} {
		if err := c.raw.List(context.Background(), list); err != nil {
			c.t.Fatal(err)
		}
		text = append(text, asJSON(c.t, list)...)
	}
	var secrets corev1.SecretList
	if err := c.raw.List(context.Background(), &secrets); err != nil {
		c.t.Fatal(err)
	}
	for _, s := range secrets.Items {
		if strings.Contains(string(s.Data["value"])+string(s.Data["token"]), key) {
			holding = append(holding, s.Namespace+"/"+s.Name)
			s.Data = nil
		}
		text = append(text, asJSON(c.t, s)...)
	}
	return text, holding
}

// formsOf gives a text as it is and as it stands in base64, at each of the three places in a longer text.
func formsOf(text string) []string {
	out := []string{text}
	for shift := range 3 {
		for _, e := range []*base64.Encoding{base64.StdEncoding, base64.URLEncoding} {
			all := e.EncodeToString(append(make([]byte, shift), text...))
			out = append(out, all[min(shift, 1)*4:len(all)-4])
		}
	}
	return append(out, hex.EncodeToString([]byte(text)))
}

func newKey() string {
	var random [24]byte
	_, _ = rand.Read(random[:]) // it does not fail
	return "sk-test-" + hex.EncodeToString(random[:])
}

type upstreamGot struct {
	Msg, Host, Path, Query, Body string
	Headers                      map[string]string
}

// A key that a person stored reaches its host in its header, and nothing else of the run ever has it.
func TestARunOfTheOperatorWithASecret(t *testing.T) {
	t.Parallel()
	aRunWithAKey(t, false)
}

// The same with a key that the client seals to the injector of the run (docs/adr/0022). No object of the cluster ever has it.
func TestARunOfTheOperatorWithASealedKey(t *testing.T) {
	t.Parallel()
	aRunWithAKey(t, true)
}

// sendSealed gives the key of the run as a client does: it checks what the core signed, seals and sends.
func sendSealed(t *testing.T, p *place, c *theCluster, key string) {
	t.Helper()
	person := must[*aviary.Client](t)(must[aviary.Place](t)(aviary.ReadPlace(p.core.place("alice"))).Open())
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	if state, err := person.States(ctx, runID, func(s string) bool { return s != "preparing" && s != "" }); err != nil || state != "waiting" {
		t.Fatalf("the run is %q: %v", state, err)
	}
	use := aviary.SecretUse{Hosts: []string{listed}, Header: "authorization", Format: "Bearer {secret}", Variable: "TOKEN"}
	send := func(digest string, use aviary.SecretUse) error {
		return person.SendSecrets(ctx, aviary.Created(runID, digest), []aviary.Secret{{Name: "token", Use: use}}, map[string][]byte{"token": []byte(key)})
	}
	if send("sha384:"+strings.Repeat("0", 96), use) == nil {
		t.Error("a value was sent for another request")
	}
	elsewhere := use
	elsewhere.Hosts = []string{otherListed}
	if err := send(c.request, elsewhere); err == nil || !strings.Contains(err.Error(), "open") {
		t.Errorf("a value for another host was taken, or refused for another reason: %v", err)
	}
	if err := send(c.request, use); err != nil {
		t.Fatal(err)
	}
	if send(c.request, use) == nil {
		t.Error("a value was taken after the last one that the run waited for")
	}
}

func aRunWithAKey(t *testing.T, sealed bool) {
	key := newKey()
	p := &place{t: t, folder: t.TempDir(), core: newCore(t), secrets: map[string][]string{}}
	word, name := v1alpha1.SecretsAllow, ""
	if sealed {
		word = v1alpha1.SecretsSealed
	}
	c := newCluster(t, p.core, word)
	if sealed {
		name = c.askWith(nil, "send")
	} else {
		name = c.ask([]byte(key), "send")
	}

	ns := runs.NamespaceOf(runUID)
	var m made
	m.keeper, m.keeperAt = &corev1.Pod{}, serviceIP+":7443"
	if err := c.raw.Get(context.Background(), client.ObjectKey{Namespace: ns, Name: "keeper"}, m.keeper); err != nil {
		t.Fatalf("no keeper: %v: %+v", err, c.run(name).Status)
	}
	var secrets corev1.SecretList
	if err := c.raw.List(context.Background(), &secrets, client.InNamespace(ns)); err != nil {
		t.Fatal(err)
	}
	for i := range secrets.Items {
		m.secrets = append(m.secrets, &secrets.Items[i])
	}
	cfg := c.operator.Config
	m.agent, m.probe = runs.AgentPod(cfg, m.keeper, c.run(name).Status, v1alpha1.ClusterPolicySpec{}, nil), runs.ProbePod(cfg, ns, m.keeper)
	published := &corev1.ConfigMap{}
	if err := c.raw.Get(context.Background(), client.ObjectKey{Namespace: cfg.System, Name: "run-" + runUID}, published); err != nil {
		t.Fatal(err)
	}
	for _, container := range m.keeper.Spec.Containers {
		for _, v := range container.VolumeMounts {
			if v.Name == "given" && container.Name != "injector" {
				t.Errorf("the container %s mounts the values", container.Name)
			}
		}
	}
	p.core.tell(published.Data["run.json"])
	m.sealed = sealed
	p.stand(&m)
	// A failed test shows the output of the processes. This runs before that, and takes the value out of it.
	t.Cleanup(func() {
		for _, one := range p.all() {
			clean := strings.ReplaceAll(one.log.String(), key, "[the key]")
			one.log.mu.Lock()
			one.log.b.Reset()
			one.log.b.WriteString(clean)
			one.log.mu.Unlock()
		}
	})
	if sealed {
		// As the operator writes it when the keeper runs and is not ready.
		var about map[string]any
		if err := json.Unmarshal([]byte(published.Data["run.json"]), &about); err != nil {
			t.Fatal(err)
		}
		about["run"].(map[string]any)["state"], about["keeper_address"] = "waiting", m.session
		p.core.shown(string(asJSON(t, about)))
		sendSealed(t, p, c, key)
	}
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	p.machine.ends()

	// The operator takes the end from the pod, as from a kubelet.
	message := read(t, p.folder+"/message")
	m.keeper.Status = corev1.PodStatus{Phase: corev1.PodSucceeded, ContainerStatuses: []corev1.ContainerStatus{{Name: "keeper", State: corev1.ContainerState{
		Terminated: &corev1.ContainerStateTerminated{Message: message, FinishedAt: metav1.Now()},
	}}}}
	if err := c.raw.Status().Update(context.Background(), m.keeper); err != nil {
		t.Fatal(err)
	}
	c.work(name)
	if s := c.run(name).Status; s.State != v1alpha1.StateCompleted {
		t.Errorf("the run is %q", s.State)
	}

	out := read(t, p.folder+"/log/stdout")
	placeholder := ""
	for line := range strings.Lines(out) {
		if value, is := strings.CutPrefix(strings.TrimSpace(line), "env TOKEN="); is {
			placeholder = value
		}
	}
	if !strings.HasPrefix(placeholder, "avx_ph_token_") || len(placeholder) != len("avx_ph_token_")+32 {
		t.Errorf("the program's variable is no placeholder")
	}

	// What the gateway answers to the program, and what reached the servers.
	answers := map[string]string{}
	for line := range strings.Lines(out) {
		if who, said, is := strings.Cut(strings.TrimSpace(line), ": "); is && !strings.HasPrefix(who, "env ") {
			answers[who] = said
		}
	}
	for who, want := range map[string]string{
		"right": "200 OK", "plain-body": "200 OK",
		// The header is right and for its host: the body passes as it is, and nothing in it is replaced.
		"header-and-body": "200 OK",
		"other-host":      "403 Forbidden", "other-header": "403 Forbidden", "body": "403 Forbidden",
	} {
		if answers[who] != want {
			t.Errorf("%s was answered %q, not %q", who, strings.ReplaceAll(answers[who], key, "[the key]"), want)
		}
	}
	digest := func(s string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(s))) }
	got := map[string]upstreamGot{}
	for _, one := range p.helpers {
		for line := range strings.Lines(one.log.String()) {
			var u upstreamGot
			if json.Unmarshal([]byte(line), &u) == nil && u.Msg == "upstream" {
				got[u.Path] = u
			}
		}
	}
	for path, body := range map[string]string{"/right": "", "/plain-body": plainBody, "/header-and-body": "key " + placeholder} {
		u := got[path]
		if u.Host != listed || u.Headers["Authorization"] != digest("Bearer "+key) {
			t.Errorf("%s: the server of the host did not get the value in its header: %v", path, u)
		}
		if u.Body != digest(body) {
			t.Errorf("%s: another body arrived", path)
		}
	}
	// A request that was refused may have begun to go out. Then it never has the value, and never a whole placeholder.
	for _, path := range []string{"/other-host", "/other-header", "/body"} {
		u, reached := got[path]
		if !reached {
			continue
		}
		for header, d := range u.Headers {
			if d == digest("Bearer "+key) || d == digest(key) || d == digest("Bearer "+placeholder) || d == digest(placeholder) {
				t.Errorf("%s: the header %s carried the value or the placeholder", path, header)
			}
		}
		if u.Body == digest("key "+key) || u.Body == digest("key "+placeholder) {
			t.Errorf("%s: the body arrived", path)
		}
	}

	// The value is in no place that the run leaves.
	p.core.stop()
	export := p.core.export(false)
	p.core.good(export)
	objects, holding := c.objects(key)
	slices.Sort(holding)
	want := []string{}
	if !sealed {
		want = []string{ns + "/" + m.keeperGiven(), team + "/token"}
	}
	if !slices.Equal(append([]string{}, holding...), want) {
		t.Errorf("the Secrets with the value are %v", holding)
	}
	write(t, p.folder+"/left/objects.json", objects)
	write(t, p.folder+"/left/export", export)
	for file, content := range p.core.results() {
		write(t, p.folder+"/left/results/"+file, content)
	}
	for i, args := range [][]string{{"verify", runID}, {"status", runID}} {
		said, _ := p.core.ask(args...)
		write(t, fmt.Sprintf("%s/left/asked-%d", p.folder, i), []byte(said))
	}
	forms := map[string][]string{"the value of the secret": formsOf(key), "the value with its format": formsOf("Bearer " + key)}
	mounted := p.folder + "/given/token"
	nowhere(t, forms, []string{p.folder, p.core.folder}, append(p.all(), p.core.all...), mounted)
	// The search would have found it: the mounted file has it.
	if sealed {
		write(t, p.folder+"/given/token", []byte(key))
	}
	if found := search(t, forms, []string{p.folder + "/given"}, nil); len(found) == 0 {
		t.Error("the search does not see the value where it is")
	}
}

// Without the word of the administrator a run that names a secret ends before anything of it is made.
func TestASecretWithoutTheWordOfTheAdministrator(t *testing.T) {
	t.Parallel()
	core := newCore(t)
	c := newCluster(t, core, "")
	key := newKey()
	name := c.ask([]byte(key), "send")
	s := c.run(name).Status
	if !s.State.Ended() || !strings.Contains(string(asJSON(t, s)), "This cluster does not allow keys for runs") {
		t.Errorf("the run is %s", asJSON(t, s))
	}
	if c.read != 0 {
		t.Errorf("the operator read a Secret of the team %d times", c.read)
	}
	var pods corev1.PodList
	var secrets corev1.SecretList
	if err := c.raw.List(context.Background(), &pods, client.MatchingLabels{}); err != nil {
		t.Fatal(err)
	}
	if err := c.raw.List(context.Background(), &secrets); err != nil {
		t.Fatal(err)
	}
	if len(pods.Items) != 1 || len(secrets.Items) != 1 || secrets.Items[0].Namespace != team { // the one pod is the core
		t.Errorf("there are %d pods and %d Secrets", len(pods.Items), len(secrets.Items))
	}
	objects, holding := c.objects(key)
	if len(holding) != 1 {
		t.Errorf("the Secrets with the value are %v", holding)
	}
	for _, form := range formsOf(key) {
		if strings.Contains(string(objects), form) {
			t.Error("an object has the value")
		}
	}
}

// keeperGiven is the name of the Secret whose files the injector of the keeper pod has.
func (m made) keeperGiven() string {
	for _, v := range m.keeper.Spec.Volumes {
		if v.Name == "given" && v.Secret != nil {
			return v.Secret.SecretName
		}
	}
	return ""
}
