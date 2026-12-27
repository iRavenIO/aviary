//go:build podroot

package together

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
)

// The run in containers with nothing but what go/operator makes: the pods with their arguments, users, rights, mounts and
// probes, and the files with their modes.

func beginPodsMade(t *testing.T, rule bool, settings map[string]any, argv ...string) (*pods, made) {
	t.Helper()
	p := &pods{t: t, folder: t.TempDir(), secrets: map[string][]string{}}
	if err := os.Chmod(filepath.Dir(p.folder), 0o711); err != nil {
		t.Fatal(err)
	}
	ip := func(line string) { command(t, append([]string{"ip"}, strings.Fields(line)...)...) }
	for _, pod := range []string{"keeper", "agent"} {
		ip("netns add " + pod)
		t.Cleanup(func() { _ = exec.Command("ip", "netns", "del", pod).Run() })
	}
	ip("link add keeper0 netns keeper type veth peer name agent0 netns agent")
	for pod, address := range map[string]string{"keeper": keeperIP, "agent": machineIP} {
		ip("-n " + pod + " addr add " + address + "/24 dev " + pod + "0")
		ip("-n " + pod + " link set " + pod + "0 up")
		ip("-n " + pod + " link set lo up")
	}
	if rule {
		command(t, "ip", "netns", "exec", "keeper", "nft",
			"add table inet rule; add chain inet rule in { type filter hook input priority 0; }; add rule inet rule in iifname keeper0 tcp dport 7444 drop")
	}

	// The name of the core is an address of the keeper's own network here, at the port of its service.
	p.core = newCore(t, "ip", "netns", "exec", "keeper")
	p.core.stop()
	p.core.address = "127.0.0.1:8445"
	p.core.start()
	m := byTheOperator(t, p.core, keeperIP, podOther, podNode, settings, argv)
	p.core.tell(m.about)
	write(t, p.folder+"/message", nil)
	modes := map[string]os.FileMode{"": 0o711, "message": 0o666, "keeper-run": 0o755}
	for _, pod := range []*corev1.Pod{m.keeper, m.agent, m.probe} {
		m.files(t, pod, func(volume string) string { return p.folder + "/" + folderOf(pod.Name, volume) })
		modes[pod.Name] = 0o755
		p.secrets["the key of the "+pod.Name] = secretOf(t, p.folder+"/"+pod.Name)
	}
	t.Cleanup(func() {
		for _, name := range []string{"agent", "probe", "keeper", "netstack", "proxy", "injector"} {
			if t.Failed() {
				b, _ := exec.Command("podman", "logs", name).CombinedOutput()
				t.Logf("%s said:\n%s", name, tail(string(b)))
			}
			_ = exec.Command("podman", "rm", "-f", "-t", "0", name).Run()
		}
	})
	for _, v := range m.keeper.Spec.Volumes {
		if v.EmptyDir != nil {
			must[[]byte](t)(exec.Command("mkdir", "-p", p.folder+"/empty/"+v.Name).Output())
			modes["empty"], modes["empty/"+v.Name] = 0o755, 0o777
		}
	}
	for name, mode := range modes {
		if err := os.Chmod(p.folder+"/"+name, mode); err != nil {
			t.Fatal(err)
		}
	}
	// The helpers first, as they wait for the keeper.
	c := m.keeper.Spec.Containers
	for _, c := range []corev1.Container{c[1], c[2], c[3], c[0]} {
		p.made(m.keeper, c)
	}
	p.made(m.probe, m.probe.Spec.Containers[0])
	p.made(m.agent, m.agent.Spec.Containers[0])
	return p, m
}

// made starts one container of a pod as a kubelet would, from the words of the operator. The programs come from this
// tree and not from an image.
func (p *pods) made(pod *corev1.Pod, c corev1.Container) {
	p.t.Helper()
	what, network := "aviary-guest", "agent" // the image of the machine starts the guest
	if len(c.Command) > 0 {
		what = strings.TrimPrefix(c.Command[0], "/usr/local/bin/")
	}
	if pod.Name == "keeper" {
		network = "keeper"
	}
	s := c.SecurityContext
	line := []string{"podman", "run", "-d", "--pull=never", "--name", c.Name, "--read-only=" + strconv.FormatBool(*s.ReadOnlyRootFilesystem), "--read-only-tmpfs=false",
		"--network=ns:/run/netns/" + network, "--user", fmt.Sprintf("%d:%d", *s.RunAsUser, *s.RunAsGroup), "-v", program(p.t, what) + ":" + placeOf(what) + ":ro"}
	for _, a := range s.Capabilities.Drop {
		line = append(line, "--cap-drop="+string(a))
	}
	for _, a := range s.Capabilities.Add {
		line = append(line, "--cap-add="+string(a))
	}
	if !*s.AllowPrivilegeEscalation {
		line = append(line, "--security-opt=no-new-privileges")
	}
	for _, e := range c.Env {
		node, _, _ := strings.Cut(podNode, ":")
		line = append(line, "-e", e.Name+"="+map[string]string{"status.podIP": keeperIP, "status.hostIP": node}[e.ValueFrom.FieldRef.FieldPath])
	}
	for _, m := range c.VolumeMounts {
		v := pod.Spec.Volumes[slices.IndexFunc(pod.Spec.Volumes, func(v corev1.Volume) bool { return v.Name == m.Name })]
		switch {
		case v.Secret != nil:
			line = append(line, "-v", p.folder+"/"+folderOf(pod.Name, v.Name)+":"+m.MountPath+":ro")
		case pod.Name == "keeper":
			line = append(line, "-v", p.folder+"/empty/"+v.Name+":"+m.MountPath)
		default:
			line = append(line, "--tmpfs="+m.MountPath+":mode=0777,exec")
		}
	}
	switch c.Name {
	case "keeper": // the kubelet makes the file, and the cluster knows the name of the core
		line = append(line, "-v", p.folder+"/message:/dev/termination-log", "--add-host=core.aviary-system.svc:127.0.0.1")
	case "proxy": // in the image
		line = append(line, "-v", program(p.t, "rules")+":/usr/local/share/aviary/rules:ro")
	case "agent": // the runtime of a pod opens the tunnel device to one with MKNOD
		line = append(line, "--device-cgroup-rule=c 10:200 rwm")
	}
	command(p.t, append(append(line, image, placeOf(what)), c.Args...)...)
}

// folderOf is where the files of a volume with a Secret lie. The key of a pod for the link is in the folder with its name.
func folderOf(pod, volume string) string {
	if pod == "keeper" && volume == "run" {
		return "keeper-run"
	}
	return pod
}

// says asks the probe of a container as a kubelet does.
func (p *pods) says(c corev1.Container, probe *corev1.Probe) bool {
	p.t.Helper()
	return exec.Command("podman", append([]string{"exec", c.Name}, probe.Exec.Command...)...).Run() == nil
}

func TestPodsOfTheOperator(t *testing.T) {
	p, m := beginPodsMade(t, true, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, "/bin/sh", "-c",
		"echo hello; for h in "+listed+" "+unlisted+"; do curl -sS -m 60 -o /dev/null -w '%{http_code}\\n' https://$h/; done; exec sleep 20")
	for _, pod := range []*corev1.Pod{m.keeper, m.agent} { // with both ready the operator says running
		c := pod.Spec.Containers[0]
		eventually(t, "the start of "+c.Name, func() bool { return p.says(c, c.StartupProbe) })
		eventually(t, "the readiness of "+c.Name, func() bool { return p.says(c, c.ReadinessProbe) })
	}
	if code := p.ends("keeper"); code != "0" {
		t.Errorf("the keeper ended with %s", code)
	}
	if m := p.place().told(); m.State != run.Completed {
		t.Errorf("%+v: %s", m, read(t, p.folder+"/message"))
	}
	if out := read(t, p.folder+"/empty/data/run/stdout"); out != "hello\n404\n403\n" {
		t.Errorf("%q", out)
	}
	p.clean()
	p.core.stop()
	if got := asked(p.core.log()); got[listed+" allowed"] != 1 || got[unlisted+" blocked"] != 1 || len(got) != 2 {
		t.Errorf("the log says %v", got)
	}
}
