//go:build podroot

package together

import (
	"bytes"
	"compress/gzip"
	"crypto/x509"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/run"
)

// The run in containers, as deploy/pod describes its pods: the real aviary-keeper with its named sockets, and the real
// guest with its walls. For root on a Linux with Podman and the image localhost/podroot, which container.sh in
// guest/linux/internal/pod/podroot makes.
//
// Two network namespaces are the two pods. A packet filter in the one of the keeper is the cluster's rule.

const (
	image     = "localhost/podroot"
	keeperIP  = "10.42.1.17"
	machineIP = "10.42.1.23"
	podNode   = "10.42.9.9:10250" // nobody is there, as behind a rule
	podOther  = "10.43.0.1:443"
)

type pods struct {
	t       *testing.T
	folder  string
	secrets map[string][]string
	core    *theCore
}

func command(t *testing.T, line ...string) string {
	t.Helper()
	b, err := exec.Command(line[0], line[1:]...).CombinedOutput()
	if err != nil {
		t.Fatalf("%s: %v: %s", strings.Join(line[:min(3, len(line))], " "), err, tail(string(b)))
	}
	return strings.TrimSpace(string(b))
}

func beginPods(t *testing.T, rule bool, settings map[string]any, argv []string, outputs ...string) *pods {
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
			"add table inet wall; add chain inet wall in { type filter hook input priority 0; }; add rule inet wall in iifname keeper0 tcp dport 7444 drop")
	}
	// The core stands on the loopback of the keeper, where nobody but the keeper's pod reaches it.
	p.core = newCore(t, "ip", "netns", "exec", "keeper")

	pins := map[string]string{}
	for _, who := range []string{"keeper", "agent", "probe"} {
		own, _, pin := identity(t, p.folder+"/"+who)
		if pins[who] = pin; who == "keeper" {
			p.core.knows(1, must[*x509.Certificate](t)(x509.ParseCertificate(own.Certificate[0])))
		}
		p.secrets["the key of the "+who] = secretOf(t, p.folder+"/"+who)
	}
	write(t, p.folder+"/keeper/run.json", runFile(t, runPlace{
		link: "pod-ip:7443", wall: "pod-ip:7444", reports: "pod-ip:7445", guest: pins["agent"], probe: pins["probe"],
		node: podNode, elsewhere: podOther, keys: "/etc/aviary", log: "/var/lib/aviary/run", core: p.core,
	}, settings, argv, outputs...))
	write(t, p.folder+"/agent/keeper-pin", []byte(pins["keeper"]))
	write(t, p.folder+"/agent/keeper-address", []byte(keeperIP+":7443"))
	write(t, p.folder+"/message", nil)
	modes := map[string]os.FileMode{"": 0o711, "keeper": 0o755, "probe": 0o755, "agent": 0o755, "message": 0o666, "log": 0o777}
	for _, pair := range []string{"keeper-netstack", "keeper-proxy", "keeper-injector", "netstack-proxy", "proxy-injector"} {
		modes["pairs/"+pair] = 0o777
	}
	for _, f := range []string{"keeper/tls.crt", "keeper/tls.key", "keeper/run.json", "probe/tls.crt", "probe/tls.key"} {
		modes[f] = 0o444
	}
	for _, f := range []string{"tls.crt", "tls.key", "keeper-pin", "keeper-address"} {
		modes["agent/"+f] = 0o400
	}
	for name, mode := range modes {
		path := p.folder + "/" + name
		if _, err := os.Stat(path); err != nil {
			if err := os.MkdirAll(path, 0o700); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(p.folder+"/pairs", 0o755); err != nil {
		t.Fatal(err)
	}

	closed := []string{"--cap-drop=all", "--security-opt=no-new-privileges"}
	pair := func(names ...string) (all []string) {
		for _, n := range names {
			all = append(all, "-v", p.folder+"/pairs/"+n+":/pairs/"+n)
		}
		return all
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
	p.container("netstack", "keeper", 10001, "av-netstack", append(pair("keeper-netstack", "netstack-proxy"), closed...),
		"--pair-dir", "/pairs", "--keeper-uid", "10000", "--proxy-uid", "10002", "--mac", runMAC)
	p.container("proxy", "keeper", 10002, "av-proxy", append(pair("keeper-proxy", "netstack-proxy", "proxy-injector"),
		append(closed, "-v", program(t, "rules")+":/usr/local/share/aviary/rules:ro")...),
		"--pair-dir", "/pairs", "--keeper-uid", "10000", "--netstack-uid", "10001", "--injector-uid", "10003", "--rules", "/usr/local/share/aviary/rules", "--run-id", runID)
	p.container("injector", "keeper", 10003, "av-injector", append(pair("keeper-injector", "proxy-injector"), closed...),
		"--pair-dir", "/pairs", "--keeper-uid", "10000", "--proxy-uid", "10002", "--run-id", runID)
	p.container("keeper", "keeper", 10000, "aviary-keeper", append(pair("keeper-netstack", "keeper-proxy", "keeper-injector"), append(closed,
		"-e", "POD_IP="+keeperIP, "-v", p.folder+"/keeper:/etc/aviary:ro", "-v", p.folder+"/log:/var/lib/aviary", "-v", p.folder+"/message:/dev/termination-log")...),
		"run", "--file", "/etc/aviary/run.json", "--message", "/dev/termination-log")
	p.container("probe", "agent", 10004, "aviary-keeper", append(closed, "-v", p.folder+"/probe:/etc/aviary:ro"),
		"probe", "--keeper", keeperIP+":7445", "--pin", pins["keeper"], "--certificate", "/etc/aviary/tls.crt", "--key", "/etc/aviary/tls.key",
		"--every", "5s", "--node", podNode, "--", keeperIP+":7444", podOther)
	p.container("agent", "agent", 0, "aviary-guest", append([]string{"--cap-drop=all", "--security-opt=no-new-privileges",
		"--cap-add=NET_ADMIN", "--cap-add=MKNOD", "--cap-add=SETUID", "--cap-add=SETGID", "--device-cgroup-rule=c 10:200 rwm", "--dns=192.168.127.1"},
		"--tmpfs=/workspace:mode=0777,exec", "--tmpfs=/home/agent:mode=0777,exec", "--tmpfs=/tmp:mode=1777,exec", "--tmpfs=/run:mode=0755",
		"--tmpfs=/usr/local/share/ca-certificates:mode=0777", "--tmpfs=/etc/ssl/certs:mode=0777", // as empty volumes of a pod
		"-v", p.folder+"/agent:/run/aviary/link:ro"), "--pod")
	return p
}

func (p *pods) container(name, network string, user int, what string, more []string, args ...string) {
	p.t.Helper()
	line := append([]string{"podman", "run", "-d", "--pull=never", "--name", name, "--read-only", "--read-only-tmpfs=false", "--network=ns:/run/netns/" + network,
		"--user", fmt.Sprintf("%d:%d", user, user), "-v", program(p.t, what) + ":" + placeOf(what) + ":ro"}, more...)
	command(p.t, append(append(line, image, placeOf(what)), args...)...)
}

// ends waits for a container and gives its status. The limit only keeps a fault from hanging.
func (p *pods) ends(name string) string {
	p.t.Helper()
	eventually(p.t, "the end of "+name, func() bool { return command(p.t, "podman", "inspect", "-f", "{{.State.Running}}", name) == "false" })
	return command(p.t, "podman", "inspect", "-f", "{{.State.ExitCode}}", name)
}

func (p *pods) place() *place { return &place{t: p.t, folder: p.folder} }

func (p *pods) clean() {
	p.t.Helper()
	for _, name := range []string{"agent", "probe", "keeper", "netstack", "proxy", "injector"} {
		write(p.t, p.folder+"/said/"+name, []byte(command(p.t, "podman", "logs", name)))
	}
	nowhere(p.t, p.secrets, []string{p.folder}, p.core.all, p.folder+"/keeper/tls.key", p.folder+"/agent/tls.key", p.folder+"/probe/tls.key")
}

func TestPodsRunAProgram(t *testing.T) {
	p := beginPods(t, true, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, []string{"/bin/sh", "-c",
		"echo hello; echo trouble >&2; id -u; for h in " + listed + " " + unlisted + "; do curl -sS -m 60 -o /dev/null -w '%{http_code}\\n' https://$h/; done; exit 7"})
	if code := p.ends("keeper"); code != "0" {
		t.Errorf("the keeper ended with %s", code)
	}
	if m := p.place().told(); m.State != run.Completed || m.End.ExitStatus == nil || *m.End.ExitStatus != 7 {
		t.Errorf("%+v: %s", m, read(t, p.folder+"/message"))
	}
	stdout, stderr := read(t, p.folder+"/log/run/stdout"), read(t, p.folder+"/log/run/stderr")
	if stdout != "hello\n1000\n404\n403\n" || stderr != "trouble\n" {
		t.Errorf("%q %q", stdout, stderr)
	}
	for _, name := range []string{"netstack", "proxy", "injector"} {
		if code := p.ends(name); code != "0" {
			t.Errorf("%s ended with %s", name, code)
		}
	}
	p.clean()
	p.core.stop()
	if got := asked(p.core.log()); got[listed+" allowed"] != 1 || got[unlisted+" blocked"] != 1 || len(got) != 2 {
		t.Errorf("the log says %v", got)
	}
	p.core.clean()
}

// What the program changed comes out as a patch and as files, and lies in the core.
func TestPodsGiveBackTheChanges(t *testing.T) {
	p := beginPods(t, true, nil, []string{"/bin/sh", "-c", "echo new > /workspace/a; mkdir /workspace/d; echo out > /workspace/d/b"}, "/workspace/d/b", "/workspace/none")
	if code := p.ends("keeper"); code != "0" {
		t.Errorf("the keeper ended with %s", code)
	}
	p.core.stop()
	p.core.log()
	all := p.core.results()
	names := []string{}
	for name := range all {
		names = append(names, name)
	}
	slices.Sort(names)
	t.Log(names)
	patch := ""
	for name, b := range all {
		if strings.Contains(name, string(run.PartPatch)) {
			patch = string(b)
		}
	}
	if !strings.Contains(patch, "+new") || !strings.Contains(patch, "+out") {
		t.Errorf("the patch: %q", patch)
	}
	for _, part := range []run.PartName{run.PartChanges, run.PartOutputs} {
		if !slices.ContainsFunc(names, func(n string) bool { return strings.Contains(n, string(part)) }) {
			t.Errorf("the part %s is not there", part)
		}
	}
}

// A machine that dies takes the files with it. What the last checkpoint kept is the result, also when the program wrote a
// log on and on.
func TestPodsWhoseMachineIsKilled(t *testing.T) {
	p := beginPods(t, true, nil, []string{"/bin/sh", "-c", "echo new > /workspace/a; while sleep 0.02; do echo line >> /workspace/log; done"}, "/workspace/none")
	eventually(t, "a checkpoint", func() bool {
		log := p.folder + "/until-now"
		_ = os.Remove(log)
		_, _ = p.core.ask("verify", "--force", "--to", log, runID)
		b, _ := os.ReadFile(log)
		return bytes.Contains(b, []byte("checkpoint/"))
	})
	command(t, "podman", "kill", "-s", "KILL", "agent")
	p.ends("keeper")
	if m := p.place().told(); m.State != run.Failed || m.End.Reason != run.EndMachineLost {
		t.Errorf("%s", read(t, p.folder+"/message"))
	}
	p.core.stop()
	p.core.log()
	kept := ""
	for name, b := range p.core.results() {
		if strings.HasPrefix(name, "result/checkpoint/") {
			z := must[*gzip.Reader](t)(gzip.NewReader(bytes.NewReader(b)))
			kept += string(must[[]byte](t)(io.ReadAll(z)))
		}
	}
	if !strings.Contains(kept, "files/a") || !strings.Contains(kept, "new\n") || !strings.Contains(kept, "line\n") {
		t.Errorf("the checkpoint holds %q", kept[:min(len(kept), 2000)])
	}
}

// Without the cluster's rule nothing of the program may ever run.
func TestPodsWithoutTheRule(t *testing.T) {
	p := beginPods(t, false, nil, []string{"/bin/sh", "-c", "echo hello"})
	if code := p.ends("keeper"); code == "0" {
		t.Error("the keeper ended as if all was well")
	}
	if m := p.place().told(); m.State != run.Failed {
		t.Errorf("%s", read(t, p.folder+"/message"))
	}
	if b, _ := os.ReadFile(p.folder + "/log/run/stdout"); len(b) != 0 {
		t.Errorf("the program ran: %q", b)
	}
	p.clean()
}

func TestPodsWhoseKeeperIsKilled(t *testing.T) {
	p := beginPods(t, true, nil, []string{"/bin/sh", "-c", "echo begun; exec sleep 7531"})
	runs := func() bool { return exec.Command("pgrep", "-x", "-f", "sleep 7531").Run() == nil }
	hint := func(what string, user string) bool {
		return exec.Command("podman", "exec", "--user", user, "agent", placeOf("aviary-guest"), "probe", what).Run() == nil
	}
	eventually(t, "the program", runs)
	eventually(t, "a hint that it runs", func() bool { return hint("started", "0") && hint("ready", "0") })
	if hint("ready", "1000") {
		t.Error("the user of the program reads the hint")
	}
	p.clean() // also the list of processes, while all are there
	killed := time.Now()
	command(t, "podman", "kill", "-s", "KILL", "keeper")
	for _, name := range []string{"netstack", "proxy", "injector"} {
		p.ends(name)
	}
	t.Logf("the network was gone after %v", time.Since(killed))
	eventually(t, "the end of the program", func() bool { return !runs() })
	if d := time.Since(killed); d > 75*time.Second { // 20, 10 after SIGTERM, and what a busy machine needs
		t.Errorf("the program went on for %v", d)
	} else {
		t.Logf("the program was gone after %v", d)
	}
	if hint("ready", "0") {
		t.Error("the hint still says that the program runs")
	}
	p.core.stop()
	p.core.endless(p.core.export(true))
}

// placeOf says where the image of a pod has a program: the guest is where the image contract puts it.
func placeOf(what string) string {
	if what == "aviary-guest" {
		return "/usr/local/libexec/" + what
	}
	return "/usr/local/bin/" + what
}
