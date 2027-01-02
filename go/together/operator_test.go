package together

import (
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io/fs"
	"maps"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	aviary "github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/keeper"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	"github.com/iRavenIO/aviary/go/operator/runs"
	"github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	runUID    = "0b1c2d3e-0000-4000-8000-000000000001"
	podImage  = "localhost/podroot@sha256:0000000000000000000000000000000000000000000000000000000000000000"
	coreInPod = "core.aviary-system.svc:8445"
)

// made is what the operator makes for one run: the three pods, and the files of their Secrets. No test here writes an
// argument or a file for a program itself, so a program that wants another one fails.
type made struct {
	keeper, agent, probe *corev1.Pod
	secrets              []*corev1.Secret
	about                string // what the core reads
	run                  *v1alpha1.Run
	session              string // where the keeper takes the calls of the core
	keeperAt             string // where the machine is told to look for its keeper
	sealed               bool   // its injector takes sealed values
}

// settingsOf gives the settings of a request as its kind has them.
func settingsOf(t *testing.T, settings map[string]any) map[string]apiextensionsv1.JSON {
	t.Helper()
	var out map[string]apiextensionsv1.JSON
	for key, value := range settings {
		if out == nil {
			out = map[string]apiextensionsv1.JSON{}
		}
		out[key] = apiextensionsv1.JSON{Raw: asJSON(t, value)}
	}
	return out
}

func byTheOperator(t *testing.T, core *theCore, keeperIP, other, node string, settings map[string]any, argv []string) (m made) {
	t.Helper()
	now := time.Now().UTC().Truncate(time.Second)
	r := &v1alpha1.Run{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "r", UID: runUID, CreationTimestamp: metav1.Time{Time: now}}}
	r.Spec = v1alpha1.RunSpec{CreatedBy: "alice", Program: v1alpha1.Program{Kind: "command"}, Interaction: "none", Life: "task", Level: v1alpha1.LevelContainer}
	for _, a := range argv {
		r.Spec.Program.Argv = append(r.Spec.Program.Argv, v1alpha1.Argument(a))
	}
	if settings[withAPerson] != nil {
		settings = maps.Clone(settings)
		delete(settings, withAPerson)
		r.Spec.Interaction = "terminal"
	}
	if asked, is := settings[withALine].(*aviary.Line); is {
		settings = maps.Clone(settings)
		delete(settings, withALine)
		r.Spec.Line = &v1alpha1.Line{Pin: v1alpha1.Digest(asked.Pin)}
		for _, c := range asked.Channels {
			r.Spec.Line.Channels = append(r.Spec.Line.Channels, v1alpha1.LineChannel(c))
		}
		r.Spec.RequestDigest = v1alpha1.Digest(run.DigestOf([]byte("the body that this client sent")))
	}
	var rule *v1alpha1.PolicyDocument
	if document, is := settings[policyOfTheServer].(string); is { // here it is that of the ClusterPolicy
		settings = maps.Clone(settings)
		delete(settings, policyOfTheServer)
		rule = &v1alpha1.PolicyDocument{Document: document, SHA384: v1alpha1.Digest(run.DigestOf([]byte(document)))}
	}
	r.Spec.Settings = settingsOf(t, settings)
	r.Status = v1alpha1.RunStatus{ID: runID, Level: v1alpha1.LevelContainer, Image: &v1alpha1.OfferedImage{Name: "base", Digest: podImage[strings.Index(podImage, "@")+1:], Reference: podImage}}

	cfg, ns := runs.Config{System: "aviary-system", KeeperImage: podImage}, runs.NamespaceOf(runUID)
	target := func(name, address string) []netcheck.Confirmed {
		return []netcheck.Confirmed{{Target: netcheck.Target{Name: name, Address: address}, ConfirmedAt: now}}
	}
	start := must[runs.Start](t)(runs.NewStart(cfg, ns, r, runs.Facts{
		Policy:  rule,
		Address: keeperIP, Core: v1alpha1.Digest(core.fingerprint), Blocked: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
		Walls: runs.Walls{Others: target("elsewhere", other), Nodes: target("node", node)},
	}, false))
	r.Status.Keeper = &v1alpha1.KeeperStatus{Number: 1, Key: start.Key}
	m.run = r
	m.about, m.secrets, m.keeper = runs.AboutRun(r), start.Secrets, start.Keeper
	m.keeper.Status.PodIP, m.keeperAt = keeperIP, keeperIP+":7443"
	m.agent, m.probe = runs.AgentPod(cfg, m.keeper, r.Status, v1alpha1.ClusterPolicySpec{}, nil), runs.ProbePod(cfg, ns, m.keeper)
	return m
}

// files writes the Secrets of a pod, each into the folder that is named for its volume, with the modes that a kubelet
// gives, and says where a container has it.
func (m made) files(t *testing.T, p *corev1.Pod, folder func(volume string) string) map[string]string {
	t.Helper()
	at := map[string]string{}
	for _, v := range p.Spec.Volumes {
		if v.Secret == nil {
			continue
		}
		i := slices.IndexFunc(m.secrets, func(s *corev1.Secret) bool { return s.Name == v.Secret.SecretName })
		if i < 0 {
			t.Fatalf("%s: there is no Secret %s", p.Name, v.Secret.SecretName)
		}
		for name, content := range m.secrets[i].Data {
			write(t, folder(v.Name)+"/"+name, content)
			if err := os.Chmod(folder(v.Name)+"/"+name, fs.FileMode(*v.Secret.DefaultMode)); err != nil { //nolint:gosec // a mode
				t.Fatal(err)
			}
		}
		for _, c := range p.Spec.Containers {
			if i := slices.IndexFunc(c.VolumeMounts, func(m corev1.VolumeMount) bool { return m.Name == v.Name }); i >= 0 {
				at[v.Name] = c.VolumeMounts[i].MountPath
			}
		}
	}
	return at
}

// flagOf gives the value of a flag of a container.
func flagOf(t *testing.T, p *corev1.Pod, container, name string) string {
	t.Helper()
	for _, c := range p.Spec.Containers {
		if i := slices.Index(c.Args, name); c.Name == container && i >= 0 && i+1 < len(c.Args) {
			return c.Args[i+1]
		}
	}
	t.Fatalf("%s/%s gets no %s", p.Name, container, name)
	return ""
}

// beginMade starts a run with what the operator made. On one machine the pods have no addresses and no folders of their
// own, so the three ports, the core and the folders in run.json are changed, and the helpers take descriptors in place of
// --pair-dir. Nothing else is.
func beginMade(t *testing.T, settings map[string]any, argv ...string) (*place, made) {
	t.Helper()
	p := &place{t: t, folder: t.TempDir(), core: newCore(t), secrets: map[string][]string{}}
	m := byTheOperator(t, p.core, "127.0.0.1", elsewhereAt, nodeAt, settings, argv)
	p.core.tell(m.about)
	p.stand(&m)
	return p, m
}

// stand starts the programs of a run with what the operator made for its pods: the keeper, the helpers, the
// probe's reports and the machine. It sets m.session.
func (p *place) stand(m *made) {
	t := p.t
	t.Helper()
	one := func(name string) func(string) string { return func(string) string { return p.folder + "/" + name } }
	// The values for the injector have a folder of their own, as they have a volume of their own.
	folders := m.files(t, m.keeper, func(volume string) string {
		if volume == "given" {
			return p.folder + "/given"
		}
		return p.folder + "/keeper"
	})
	m.files(t, m.agent, one("guest"))
	m.files(t, m.probe, one("probe"))
	for _, who := range []string{"keeper", "guest", "probe"} {
		p.secrets["the key of the "+who] = secretOf(t, p.folder+"/"+who)
	}

	link, wall, reports, canary := free(t), free(t), free(t), free(t)
	if to := read(t, p.folder+"/guest/keeper-address"); to != m.keeperAt {
		t.Fatalf("the machine looks for its keeper at %s", to)
	}
	file := flagOf(t, m.keeper, "keeper", "--file")
	text := read(t, p.folder+"/keeper/"+strings.TrimPrefix(file, folders["run"]+"/"))
	m.session = free(t)
	for from, here := range map[string]string{
		`"pod-ip:8443"`: `"` + m.session + `"`, `"pod-ip:7443"`: `"` + link + `"`, `"pod-ip:7444"`: `"` + wall + `"`, `"pod-ip:7445"`: `"` + reports + `"`, `"pod-ip:7446"`: `"` + canary + `"`, `"` + coreInPod + `"`: `"` + p.core.address + `"`,
		`"` + folders["run"] + "/": `"` + p.folder + "/keeper/", `"` + folders["link"] + "/": `"` + p.folder + "/keeper/", `"/var/lib/aviary/run"`: `"` + p.folder + `/log"`,
	} {
		if !strings.Contains(text, from) {
			t.Fatalf("run.json has no %s", from)
		}
		text = strings.ReplaceAll(text, from, here)
	}
	write(t, p.folder+"/run.json", []byte(text))
	var listed struct {
		Walls struct{ Others, Nodes []netcheck.Confirmed }
	}
	if err := json.Unmarshal([]byte(text), &listed); err != nil || len(listed.Walls.Nodes) == 0 {
		t.Fatalf("run.json lists no node: %v", err)
	}
	tried, ownNode := []string{}, listed.Walls.Nodes[0].Address
	for _, to := range append(listed.Walls.Others, listed.Walls.Nodes...) {
		tried = append(append(tried, to.Address), to.Endpoints...)
	}
	keeperPin := read(t, p.folder+"/guest/keeper-pin")
	write(t, p.folder+"/guest.json", asJSON(t, guestFile{Address: link, Certificate: p.folder + "/guest/tls.crt", Key: p.folder + "/guest/tls.key", Pin: keeperPin}))
	probe := must[tls.Certificate](t)(tls.LoadX509KeyPair(p.folder+"/probe/tls.crt", p.folder+"/probe/tls.key"))
	if flagOf(t, m.probe, "probe", "--pin") != keeperPin {
		t.Fatal("the probe and the machine know two keepers")
	}

	// The helpers, with the descriptors that they take on a Mac.
	rules := must[string](t)(filepath.Abs("../../apps/Aviary/Resources/rules"))
	netstackProxy, proxyNetstack := sockets(t, syscall.SOCK_STREAM)
	proxyInjector, injectorProxy := sockets(t, syscall.SOCK_STREAM)
	frames, framesOfHelper := sockets(t, syscall.SOCK_DGRAM)
	ends := []*os.File{frames}
	helper := func(name string, first []*os.File, args ...string) {
		for range 2 { // control, then records
			ours, theirs := sockets(t, syscall.SOCK_STREAM)
			ends, first = append(ends, ours), append(first, theirs)
		}
		c := exec.Command(program(t, name), args...)
		if name == "av-injector" && (folders["given"] != "" || m.sealed) {
			c = exec.Command(injectorWithGiven(t), args...)
			c.Env = append(os.Environ(), sealingName+"=yes")
			if folders["given"] != "" {
				c.Env = append(c.Env, givenName+"="+p.folder+"/given")
			}
		}
		c.ExtraFiles = first
		p.helpers = append(p.helpers, start(t, name, c))
	}
	helper("av-netstack", []*os.File{framesOfHelper, netstackProxy}, "--vm-fd", "3", "--proxy-fd", "4", "--control-fd", "5", "--record-fd", "6", "--mac", flagOf(t, m.keeper, "netstack", "--mac"))
	helper("av-proxy", []*os.File{proxyNetstack, proxyInjector}, "--netstack-fd", "3", "--injector-fd", "4", "--control-fd", "5", "--record-fd", "6", "--rules", rules, "--run-id", flagOf(t, m.keeper, "proxy", "--run-id"))
	helper("av-injector", []*os.File{injectorProxy}, "--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id", flagOf(t, m.keeper, "injector", "--run-id"))

	if slices.ContainsFunc(m.keeper.Spec.Containers, func(c corev1.Container) bool { return c.Name == "line" }) {
		keeperLine, lineKeeper := sockets(t, syscall.SOCK_STREAM)
		ours, theirs := ends, []*os.File{lineKeeper}
		for range 2 { // control, then records
			a, b := sockets(t, syscall.SOCK_STREAM)
			ours, theirs = append(ours, a), append(theirs, b)
		}
		c := exec.Command(lineProgram(t))
		c.Env, c.ExtraFiles = append(os.Environ(), "AVIARY_TEST_LINE=yes"), theirs
		p.helpers = append(p.helpers, start(t, "av-line", c))
		ends = append(ours, keeperLine)
	}

	self := must[string](t)(os.Executable())
	c := exec.Command(self, p.folder+"/run.json", p.folder+"/message")
	c.Env, c.ExtraFiles = append(os.Environ(), roleName+"=keeper"), ends
	p.keeper = start(t, "aviary-keeper", c)

	// The probe pod tells that it reached nothing. The real probe would reach all: no rule stands between here and there.
	ctx, stop := context.WithCancel(context.Background())
	t.Cleanup(stop)
	pin := must[[48]byte](t)(func() ([48]byte, error) { p, err := keeper.ParsePin(keeperPin); return p, err }())
	go func() {
		for ctx.Err() == nil {
			_ = keeper.Report{Tried: append([]string{wall}, tried...), Reached: []string{}, Node: ownNode}.Send(ctx, reports, probe, pin)
			select {
			case <-ctx.Done():
			case <-time.After(time.Second):
			}
		}
	}()

	c = exec.Command(self, p.folder+"/guest.json")
	c.Env = append(os.Environ(), roleName+"=guest")
	p.machine = start(t, "the machine", c)
}

// tell puts what the operator says about a run where a core finds it.
func (c *theCore) tell(about string) {
	c.t.Helper()
	var file map[string]any
	if err := json.Unmarshal([]byte(about), &file); err != nil {
		c.t.Fatal(err)
	}
	access, _ := file["access"].([]any)
	for i, public := range c.public { // those of `aviary-run` in these tests
		access = append(access, accessOf(fmt.Sprint("test", i), public))
	}
	file["access"] = access
	write(c.t, c.folder+"/place/configmaps/run-"+runUID+"/run.json", asJSON(c.t, file))
}

func accessOf(name, public string) map[string]any {
	at := func(d time.Duration) string { return time.Now().Add(d).UTC().Format(time.RFC3339) }
	return map[string]any{"name": name, "public_key": public, "role": "use", "created_by": "alice", "created_at": at(-time.Second), "expires_at": at(time.Hour)}
}

// read says what the operator makes of the end of this keeper: its exit status and its message, as a kubelet gives them.
func (m made) read(t *testing.T, code int, message string) v1alpha1.RunStatus {
	t.Helper()
	pod := m.keeper.DeepCopy()
	pod.Status = corev1.PodStatus{Phase: corev1.PodSucceeded, ContainerStatuses: []corev1.ContainerStatus{{Name: "keeper", State: corev1.ContainerState{
		Terminated: &corev1.ContainerStateTerminated{ExitCode: int32(code), Message: message}, //nolint:gosec // a status
	}}}}
	if code != 0 {
		pod.Status.Phase = corev1.PodFailed
	}
	got := runs.StatusOf(pod)
	if got == nil || got.End == nil {
		t.Fatalf("the operator takes the run for lost: %d %s", code, message)
	}
	return *got
}

// shown is the run as the core gives it to a client with the key of an access.
func (c *theCore) shown(about string) func() run.Run {
	c.t.Helper()
	person := c.person
	var file map[string]any
	if err := json.Unmarshal([]byte(about), &file); err != nil {
		c.t.Fatal(err)
	}
	file["access"] = []any{accessOf("a", base64.StdEncoding.EncodeToString(person.Leaf.RawSubjectPublicKeyInfo))}
	c.tell(string(asJSON(c.t, file)))
	caller := &http.Client{Transport: session.Client{Own: person, Fingerprint: c.fingerprint}.Transport(new(net.Dialer).DialContext, 1)}
	c.t.Cleanup(caller.CloseIdleConnections)
	return func() (out run.Run) {
		a, err := caller.Get("https://" + c.calls + "/runs/" + runID)
		if err != nil {
			return out
		}
		defer func() { _ = a.Body.Close() }()
		if a.StatusCode == http.StatusOK {
			_ = json.NewDecoder(a.Body).Decode(&out)
		}
		return out
	}
}

// A run that the operator made reaches a host of its list and no other, is running for a client of the core, and ends.
func TestARunOfTheOperator(t *testing.T) {
	t.Parallel()
	p, m := beginMade(t, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, "/bin/sh", "-c", "echo $$; exec sleep 600")
	pid, look := p.pid(), p.core.shown(m.about)
	eventually(t, "a run that is running", func() bool { return look().State == run.Running })
	if r := look(); r.ID != runID || r.CreatedBy.ID != "alice" || len(r.Program.Argv) != 3 || r.Image == nil || r.Image.Name != "base" {
		t.Errorf("a client sees %+v", r)
	}
	p.clean()
	p.keeper.signal(syscall.SIGTERM)
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	eventually(t, "the end in the core", func() bool { return look().State == run.Interrupted })
	eventually(t, "the end of the program", gone(pid))
	p.machine.ends()
	if all := p.records(); all[0].Attrs["state"] != "running" || all[len(all)-1].Attrs["state"] != "interrupted" {
		t.Errorf("the log says %+v and %+v", all[0], all[len(all)-1])
	}
}

func TestHostsInARunOfTheOperator(t *testing.T) {
	t.Parallel()
	p, m := beginMade(t, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, "fetch", listed, unlisted)
	p.core.shown(m.about)
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	if s := m.read(t, 0, read(t, p.folder+"/message")); s.State != v1alpha1.StateCompleted || s.End.Reason != v1alpha1.EndExited || s.End.ExitStatus == nil || *s.End.ExitStatus != 0 {
		t.Errorf("the operator says %+v", s)
	}
	if out := read(t, p.folder+"/log/stdout"); out != listed+": 404 Not Found\n"+unlisted+": 403 Forbidden\n" {
		t.Errorf("the program got %q", out)
	}
	if got := asked(p.records()); got[listed+" allowed"] != 1 || got[unlisted+" blocked"] != 1 || len(got) != 2 {
		t.Errorf("the log says %v", got)
	}
	p.clean()
}

// The keeper is killed. The next one that the operator makes, run by the real program, writes the end, and the operator reads it.
func TestTheNextKeeperOfTheOperator(t *testing.T) {
	t.Parallel()
	p, m := beginMade(t, nil, "/bin/sh", "-c", "echo $$; exec sleep 600")
	pid := p.pid()
	p.keeper.signal(syscall.SIGKILL)
	p.keeper.ends()
	for _, h := range p.helpers {
		h.ends()
	}

	later := must[runs.Start](t)(runs.LaterStart(runs.Config{System: "aviary-system", KeeperImage: podImage}, runs.NamespaceOf(runUID), m.run, runs.Facts{
		Address: "127.0.0.1", Core: v1alpha1.Digest(p.core.fingerprint), Blocked: []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
	}, m.agent, 2, false))
	m.run.Status.Keeper = &v1alpha1.KeeperStatus{Number: 2, Key: later.Key}
	p.core.tell(runs.AboutRun(m.run))
	m.secrets, m.keeper = append(m.secrets, later.Secrets...), later.Keeper
	at := m.files(t, later.Keeper, func(volume string) string { return p.folder + "/next-" + volume })
	p.secrets["the key of the next keeper"] = []string{read(t, p.folder+"/next-run/core.key")}

	var was struct {
		Link struct{ Listen string }
	}
	if err := json.Unmarshal([]byte(read(t, p.folder+"/run.json")), &was); err != nil {
		t.Fatal(err)
	}
	args := later.Keeper.Spec.Containers[0].Args
	text := strings.NewReplacer(`"pod-ip:7443"`, `"`+was.Link.Listen+`"`, `"`+coreInPod+`"`, `"`+p.core.address+`"`, `"`+at["run"]+"/", `"`+p.folder+"/next-run/",
		`"`+at["link"]+"/", `"`+p.folder+"/next-link/", `"/var/lib/aviary/run"`, `"`+p.folder+`/next-log"`).Replace(read(t, p.folder+"/next-run/run.json"))
	write(t, p.folder+"/next.json", []byte(text))
	line := []string{}
	for _, a := range args {
		line = append(line, strings.NewReplacer(at["run"]+"/run.json", p.folder+"/next.json", "/dev/termination-log", p.folder+"/next-message").Replace(a))
	}
	write(t, p.folder+"/next-message", nil)
	c := exec.Command(program(t, "aviary-keeper"), append(line, "--state", "")...)
	c.Env = append(os.Environ(), "POD_IP=127.0.0.1")
	code := start(t, "the next keeper", c).ends()
	if got := m.read(t, code, read(t, p.folder+"/next-message")); got.State != v1alpha1.StateInterrupted || got.End.Reason != v1alpha1.EndKeeperLost {
		t.Errorf("the operator reads %+v", got)
	}
	eventually(t, "the end of the program", gone(pid))
	all, ends := p.records(), 0
	for _, r := range all {
		if r.Attrs["marker"] == "end" {
			ends++
		}
	}
	if last := all[len(all)-1]; ends != 1 || last.Attrs["state"] != "interrupted" {
		t.Errorf("%d ends, and the log ends with %+v", ends, last)
	}
}

// TestTheInjectorTakesTheLoginOfAClone starts the real injector with the arguments and the file that the operator makes. It
// reads the login first, and then stops at the sockets of the pod or, on a Mac, at the filter that only Linux has.
func TestTheInjectorTakesTheLoginOfAClone(t *testing.T) {
	t.Parallel()
	r := &v1alpha1.Run{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "r", UID: runUID, CreationTimestamp: metav1.Now()}}
	r.Spec = v1alpha1.RunSpec{CreatedBy: "alice", Program: v1alpha1.Program{Kind: "command", Argv: []v1alpha1.Argument{"true"}}, Interaction: "none", Life: "task", Level: v1alpha1.LevelContainer,
		Inputs: &v1alpha1.Inputs{Files: &v1alpha1.Files{Kind: "git", URL: "https://git.example.com/a.git", KubernetesSecret: &v1alpha1.SecretKey{Name: "work", Key: "login"}}}}
	r.Status = v1alpha1.RunStatus{ID: runID, Level: v1alpha1.LevelContainer, Image: &v1alpha1.OfferedImage{Name: "base", Digest: podImage[strings.Index(podImage, "@")+1:], Reference: podImage}}
	start := must[runs.Start](t)(runs.NewStart(runs.Config{System: "aviary-system", KeeperImage: podImage}, runs.NamespaceOf(runUID), r, runs.Facts{
		Address: "10.0.0.1", Core: v1alpha1.Digest("sha384:" + strings.Repeat("a", 96)), Given: map[string][]byte{"files.git": []byte("me:the-login")},
	}, false))
	folder := t.TempDir()
	at := made{secrets: start.Secrets}.files(t, start.Keeper, func(volume string) string { return folder + "/" + volume })
	c := start.Keeper.Spec.Containers
	args := c[slices.IndexFunc(c, func(c corev1.Container) bool { return c.Name == "injector" })].Args
	ends := func() string {
		ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
		defer cancel()
		line := []string{}
		for _, a := range args {
			line = append(line, strings.NewReplacer(at["given"], folder+"/given", "/run/aviary/pairs", folder+"/pairs").Replace(a))
		}
		out, err := exec.CommandContext(ctx, program(t, "av-injector"), line...).CombinedOutput()
		if err == nil || strings.Contains(string(out), "the-login") {
			t.Errorf("the injector ended with %v: %s", err, out)
		}
		return string(out)
	}
	with := ends()
	if strings.Contains(with, "login") || strings.Contains(with, "files.git") || strings.Contains(with, "flag") || strings.Contains(with, "usage") {
		t.Errorf("the injector does not take what the operator gives: %s", with)
	}
	if err := os.Remove(folder + "/given/files.git"); err != nil {
		t.Fatal(err)
	}
	if without := ends(); without == with {
		t.Errorf("the injector does not look at the login: %s", without)
	}
}
