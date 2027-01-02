package together

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/keeper"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const (
	runID       = "run_01K7ZC4Q8R2M5T9V3X6Y0B1D2E"
	runMAC      = "02:a7:1c:00:00:01"
	nodeAt      = "192.0.2.10:10250"
	elsewhereAt = "192.0.2.1:443"
	listed      = "api.openai.com" // the stand-in server has a certificate for it
	unlisted    = "example.org"

	withAPerson       = "terminal" // among the settings of a test: the run has a terminal, so a person can be asked
	policyOfTheServer = "policy"   // among the settings of a test: the document that its caller sends with the run
)

// keeperRole does what `aviary-keeper run` does with a file of a run. Only its way to the helpers is another: seven
// descriptors in place of the named sockets that a Mac does not have. The driver, the link and the store are the same.
func keeperRole(ctx context.Context, file, message string) error {
	f, err := keeper.ReadFile(file)
	if err != nil {
		return err
	}
	c, err := f.Config("127.0.0.1")
	if err != nil {
		return err
	}
	c.OwnNode = "192.0.2.250" // the address of the keeper's own node, which the pod has in HOST_IP
	var conns pod.Conns
	for i, to := range []*net.Conn{&conns.Netstack.Frames, &conns.Netstack.Control, &conns.Netstack.Records,
		&conns.Proxy.Control, &conns.Proxy.Records, &conns.Injector.Control, &conns.Injector.Records} {
		h := os.NewFile(uintptr(3+i), "helper") //nolint:gosec // small
		if *to, err = net.FileConn(h); err != nil {
			return err
		}
		_ = h.Close()
	}
	if c.Request.Line != nil { // three more
		var streams net.Conn
		for i, to := range []*net.Conn{&conns.Line.Control, &conns.Line.Records, &streams} {
			h := os.NewFile(uintptr(10+i), "av-line") //nolint:gosec // small
			if *to, err = net.FileConn(h); err != nil {
				return err
			}
			_ = h.Close()
		}
		conns.Streams = pod.NewStreams(streams.(*net.UnixConn))
	}
	c.Connect = func(context.Context) (*pod.Conns, error) { return &conns, nil }
	k, err := keeper.New(c)
	if err != nil {
		return err
	}
	defer k.Close()
	r, err := k.Drive(ctx)
	b, wrong := json.Marshal(map[string]any{"state": r.State, "end": r.End, "failure": r.Failure, "log": "whole"}) // as `aviary-keeper run` does
	return errors.Join(err, k.LogFault(), wrong, os.WriteFile(message, b, 0o600))
}

// identity writes a key with its certificate, as the operator does for each run, and gives the pin.
func identity(t *testing.T, folder string) (own tls.Certificate, pin link.Pin, pinned string) {
	t.Helper()
	own, pin, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	der := must[[]byte](t)(x509.MarshalPKCS8PrivateKey(own.PrivateKey))
	write(t, folder+"/tls.crt", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: own.Certificate[0]}))
	write(t, folder+"/tls.key", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
	return own, pin, keeper.PinText(must[*x509.Certificate](t)(x509.ParseCertificate(own.Certificate[0])))
}

// secretOf gives the forms in which a key could turn up.
func secretOf(t *testing.T, folder string) []string {
	t.Helper()
	lines := strings.Split(read(t, folder+"/tls.key"), "\n")
	return []string{lines[1]} // the PKCS 8 head is in it too, so a part of the key is not enough to match
}

// ports are those below the range from which the system takes a port for an outgoing connection, on Linux and on a Mac. A port
// of that range can be gone before the program that shall listen there has started.
var ports atomic.Uint32

// free gives an address of this machine where nobody listens, and gives none twice.
func free(t *testing.T) string {
	t.Helper()
	const first, many = 20000, 12000
	begin := uint32(os.Getpid()) * 131 //nolint:gosec // only to part two processes
	for range many {
		address := fmt.Sprint("127.0.0.1:", first+(begin+ports.Add(1))%many)
		if l, err := net.Listen("tcp", address); err == nil {
			_ = l.Close()
			return address
		}
	}
	t.Fatal("no port is free")
	return ""
}

// place is one run on this machine: the keeper, its three helpers and the machine, each a process.
type place struct {
	t               *testing.T
	folder          string
	keeper, machine *process
	helpers         []*process
	secrets         map[string][]string
	core            *theCore
	entries         []entry
}

func sockets(t *testing.T, kind int) (*os.File, *os.File) {
	t.Helper()
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, kind, 0)
	if err != nil {
		t.Fatal(err)
	}
	syscall.CloseOnExec(fds[0])
	syscall.CloseOnExec(fds[1])
	return os.NewFile(uintptr(fds[0]), "a"), os.NewFile(uintptr(fds[1]), "b") //nolint:gosec // descriptors
}

// runPlace is what differs between one machine and pods.
type runPlace struct {
	link, wall, reports, node, elsewhere string // addresses
	guest, probe                         string // pins
	keys, log                            string // folders
	core                                 *theCore
}

// runFile is run.json. more are files of the machine that the run gives back, beside its changes.
func runFile(t *testing.T, at runPlace, settings map[string]any, argv []string, more ...string) []byte {
	t.Helper()
	now := time.Now().UTC().Truncate(10 * time.Millisecond) // it ends in 0: the form of a time must hold
	target := func(name, address string) keeper.Target {
		return keeper.Target{Name: name, Address: address, Confirmed: now}
	}
	command := map[string]any{"kind": "command", "argv": argv}
	request := map[string]any{"program": command, "interaction": "none", "life": "task", "level": "container", "paused_status": 7}
	if document, is := settings[policyOfTheServer].(string); is {
		settings = maps.Clone(settings)
		delete(settings, policyOfTheServer)
		request["policy"] = map[string]string{"document": document, "sha384": run.DigestOf([]byte(document))}
	}
	if settings != nil {
		request["settings"] = settings
	}
	if len(more) > 0 {
		request["results"] = map[string]any{"changes": true, "outputs": more}
	}
	return asJSON(t, map[string]any{
		"run": map[string]any{
			"id": runID, "state": "preparing", "state_since": run.Time{Time: now}, "created_at": run.Time{Time: now}, "program": command,
			"created_by": map[string]string{"kind": "key", "id": "test", "vouched_by": "cluster"}, "interaction": "none", "life": "task", "level": "container",
		},
		"request": request,
		"link":    map[string]string{"listen": at.link, "certificate": at.keys + "/tls.crt", "key": at.keys + "/tls.key", "guest": at.guest},
		"helpers": map[string]any{"folder": "/pairs", "users": map[string]int{"netstack": 10001, "proxy": 10002, "injector": 10003}},
		"mac":     runMAC,
		"walls": map[string]any{
			"listen": []string{at.wall}, "reports": at.reports, "probe": at.probe, "every_seconds": 5,
			"others": []keeper.Target{target("elsewhere", at.elsewhere)}, "nodes": []keeper.Target{target("node", at.node)},
		},
		"core":    map[string]string{"address": at.core.address, "fingerprint": at.core.fingerprint},
		"blocked": []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")}, "folder": at.log,
		"log_bytes": 64 << 20, "output_bytes": 1 << 20, "volume_bytes": int64(8) << 30, "most_minutes": 60, "checkpoint_seconds": 2,
	})
}

func begin(t *testing.T, settings map[string]any, argv ...string) *place {
	t.Helper()
	p := &place{t: t, folder: t.TempDir(), secrets: map[string][]string{}}
	own, _, keeperPin := identity(t, p.folder+"/keeper")
	p.core = newCore(t)
	p.core.knows(1, must[*x509.Certificate](t)(x509.ParseCertificate(own.Certificate[0])))
	_, _, guestPin := identity(t, p.folder+"/guest")
	probe, _, probePin := identity(t, p.folder+"/probe")
	for _, who := range []string{"keeper", "guest", "probe"} {
		p.secrets["the key of the "+who] = secretOf(t, p.folder+"/"+who)
	}

	link, wall, reports := free(t), free(t), free(t)
	write(t, p.folder+"/run.json", runFile(t, runPlace{
		link: link, wall: wall, reports: reports, guest: guestPin, probe: probePin, node: nodeAt, elsewhere: elsewhereAt, core: p.core,
		keys: p.folder + "/keeper", log: p.folder + "/log",
	}, settings, argv))
	write(t, p.folder+"/guest.json", asJSON(t, guestFile{Address: link, Certificate: p.folder + "/guest/tls.crt", Key: p.folder + "/guest/tls.key", Pin: keeperPin}))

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
		c.ExtraFiles = first
		p.helpers = append(p.helpers, start(t, name, c))
	}
	helper("av-netstack", []*os.File{framesOfHelper, netstackProxy}, "--vm-fd", "3", "--proxy-fd", "4", "--control-fd", "5", "--record-fd", "6", "--mac", runMAC)
	helper("av-proxy", []*os.File{proxyNetstack, proxyInjector}, "--netstack-fd", "3", "--injector-fd", "4", "--control-fd", "5", "--record-fd", "6", "--rules", rules, "--run-id", runID)
	helper("av-injector", []*os.File{injectorProxy}, "--proxy-fd", "3", "--control-fd", "4", "--record-fd", "5", "--run-id", runID)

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
			_ = keeper.Report{Tried: []string{wall, elsewhereAt, nodeAt}, Reached: []string{}, Node: nodeAt}.Send(ctx, reports, probe, pin)
			select {
			case <-ctx.Done():
			case <-time.After(time.Second):
			}
		}
	}()

	c = exec.Command(self, p.folder+"/guest.json")
	c.Env = append(os.Environ(), roleName+"=guest")
	p.machine = start(t, "the machine", c)
	return p
}

// told is what the keeper writes for the kubelet at the end.
type told struct {
	State run.State `json:"state"`
	End   run.End   `json:"end"`
}

func (p *place) told() (m told) {
	p.t.Helper()
	if err := json.Unmarshal([]byte(read(p.t, p.folder+"/message")), &m); err != nil {
		p.t.Fatal(err)
	}
	return m
}

type entry struct {
	Seq                    int
	Kind, Outcome, Summary string
	Attrs                  map[string]any
}

// records ends the core, takes the log of the run out of it and has a client check it.
func (p *place) records() []entry {
	p.t.Helper()
	if p.entries == nil {
		if out, code := p.core.ask("verify", runID); code != 0 {
			p.t.Errorf("aviary-run verify ended with %d: %s", code, out)
		}
		p.core.stop()
		p.entries = p.core.log()
	}
	return p.entries
}

func (p *place) all() []*process { return append([]*process{p.keeper, p.machine}, p.helpers...) }

// clean says that no key of the run is anywhere but in its own file, while the processes still run or after.
func (p *place) clean() {
	p.t.Helper()
	nowhere(p.t, p.secrets, []string{p.folder}, append(p.all(), p.core.all...), p.folder+"/keeper/tls.key", p.folder+"/guest/tls.key", p.folder+"/probe/tls.key")
}

// A caller that is signed in sends the document of its server with the run. A host that it closes stays closed, also for a
// request that lists it.
func TestAHostThatTheServerCloses(t *testing.T) {
	t.Parallel()
	p := begin(t, map[string]any{
		"run.network.mode": "allowlist", "run.network.allow": []string{listed, unlisted},
		policyOfTheServer: "schema: 1\nkind: Policy\nid: acme\nversion: 1\nforce: {run: {network: {deny: [" + unlisted + "]}}}\n",
	}, "fetch", listed, unlisted)
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	if out := read(t, p.folder+"/log/stdout"); out != listed+": 404 Not Found\n"+unlisted+": 403 Forbidden\n" {
		t.Errorf("the program got %q", out)
	}
	if got := asked(p.records()); got[listed+" allowed"] != 1 || got[unlisted+" blocked"] != 1 || len(got) != 2 {
		t.Errorf("the log says %v", got)
	}
}

func TestAProgramRunsAndEnds(t *testing.T) {
	t.Parallel()
	p := begin(t, nil, "/bin/sh", "-c", "echo hello; echo trouble >&2; exit 7")
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	if m := p.told(); m.State != run.Completed || m.End.Reason != run.EndPaused || m.End.ExitStatus == nil || *m.End.ExitStatus != 7 {
		t.Errorf("%+v", m)
	}
	if o, e := read(t, p.folder+"/log/stdout"), read(t, p.folder+"/log/stderr"); o != "hello\n" || e != "trouble\n" {
		t.Errorf("%q %q", o, e)
	}
	if out, code := p.core.ask("result", runID); code != 0 {
		t.Errorf("aviary-run result ended with %d: %s", code, out)
	}
	all := p.records()
	if last := all[len(all)-1]; last.Attrs["marker"] != "end" || last.Attrs["state"] != "completed" || last.Attrs["reason"] != "paused" {
		t.Errorf("the log ends with %+v", last)
	}
	closed := false
	for _, r := range all {
		closed = closed || r.Kind == "process" && r.Attrs["exit"] == 7.0
	}
	if !closed {
		t.Errorf("the log does not have the exit status: %+v", all)
	}
	for _, h := range p.helpers {
		if code := h.ends(); code != 0 {
			t.Errorf("%s ended with %d", h.name, code)
		}
	}
	p.clean()
}

func TestAHostOnTheListAndOneThatIsNot(t *testing.T) {
	t.Parallel()
	p := begin(t, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, "fetch", listed, unlisted)
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	if out := read(t, p.folder+"/log/stdout"); out != listed+": 404 Not Found\n"+unlisted+": 403 Forbidden\n" {
		t.Errorf("the program got %q", out)
	}
	if got := asked(p.records()); got[listed+" allowed"] != 1 || got[unlisted+" blocked"] != 1 || len(got) != 2 {
		t.Errorf("the log says %v", got)
	}
	// Only the injector goes out, and it was never asked for the other host. What it said is whole when it has ended.
	p.helpers[2].ends()
	injector := p.helpers[2].log.String()
	if !strings.Contains(injector, listed) || strings.Contains(injector, unlisted) {
		t.Errorf("the way out was asked for:\n%s", injector)
	}
	p.clean()
}

// asked counts the requests in a log, by host and decision.
func asked(all []entry) map[string]int {
	n := map[string]int{}
	for _, r := range all {
		if d, is := r.Attrs["decision"].(string); is {
			n[fmt.Sprint(r.Attrs["host"], " ", d)]++
		}
	}
	return n
}

// The core dies while the program works, and comes back. The keeper keeps what the core has not confirmed.
func TestTheCoreIsKilledDuringARun(t *testing.T) {
	t.Parallel()
	const times = 60
	p := begin(t, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, append([]string{"fetch"}, slices.Repeat([]string{listed}, times)...)...)
	eventually(t, "some output", func() bool {
		b, _ := os.ReadFile(p.folder + "/log/stdout")
		return strings.Count(string(b), "\n") > times/10
	})
	p.core.now.signal(syscall.SIGKILL)
	p.core.now.ends()
	during, _ := os.ReadFile(p.folder + "/log/stdout")
	if strings.Count(string(during), "\n") >= times {
		t.Error("the run was over before the core died: this shows nothing")
	}
	p.core.start()
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	if got := asked(p.records()); got[listed+" allowed"] != times || len(got) != 1 {
		t.Errorf("the log says %v, not %d", got, times)
	}
	p.clean()
	p.core.clean()
}

// pid is the number of the program of the run, which prints it first.
func (p *place) pid() int {
	p.t.Helper()
	var pid int
	eventually(p.t, "the output of the program", func() bool {
		b, _ := os.ReadFile(p.folder + "/log/stdout")
		n, _ := fmt.Sscanf(string(b), "%d\n", &pid)
		return n == 1
	})
	return pid
}

func gone(pid int) func() bool {
	return func() bool { return errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) }
}

// A pod that is taken away gets SIGTERM first.
func TestTheKeeperIsToldToEnd(t *testing.T) {
	t.Parallel()
	p := begin(t, nil, "/bin/sh", "-c", "echo $$; exec sleep 600")
	pid := p.pid()
	p.keeper.signal(syscall.SIGTERM)
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	m := p.told()
	if m.State != run.Interrupted || m.End.Reason == "" {
		t.Errorf("%+v", m)
	}
	ended := false
	for _, r := range p.records() {
		if r.Attrs["marker"] == "end" {
			ended = r.Attrs["state"] == "interrupted"
		}
	}
	if !ended {
		t.Error("the log does not say that the run was interrupted")
	}
	eventually(t, "the end of the program", gone(pid))
	p.clean()
}

// A keeper that dies takes the network and the program with it. The next one writes the end.
func TestTheKeeperIsKilled(t *testing.T) {
	t.Parallel()
	p := begin(t, nil, "/bin/sh", "-c", "echo $$; exec sleep 600")
	pid := p.pid()
	p.clean() // also the list of processes, while all of them are there
	p.keeper.signal(syscall.SIGKILL)
	p.keeper.ends()
	killed := time.Now()
	for _, h := range p.helpers {
		h.ends()
	}
	if d := time.Since(killed); d > 20*time.Second {
		t.Errorf("the network was there for %v", d)
	}
	p.machine.ends()
	eventually(t, "the end of the program", gone(pid))
	if d := time.Since(killed); d > 90*time.Second { // 20, and what a busy machine needs
		t.Errorf("the program went on for %v", d)
	}
	if out, code := p.core.ask("verify", runID); code == 0 {
		t.Errorf("a log without an end is good: %s", out)
	}

	// The operator sees that the pod is gone and starts the next keeper, with a key of its own.
	own, _, _ := identity(t, p.folder+"/next")
	p.secrets["the key of the next keeper"] = secretOf(t, p.folder+"/next")
	p.core.knows(2, must[*x509.Certificate](t)(x509.ParseCertificate(own.Certificate[0])))
	var file map[string]any
	if err := json.Unmarshal([]byte(read(t, p.folder+"/run.json")), &file); err != nil {
		t.Fatal(err)
	}
	file["number"], file["folder"] = 2, p.folder+"/next-log"
	link := file["link"].(map[string]any)
	link["certificate"], link["key"] = p.folder+"/next/tls.crt", p.folder+"/next/tls.key"
	write(t, p.folder+"/next.json", asJSON(t, file))
	next := start(t, "the next keeper", exec.Command(program(t, "aviary-keeper"), "run", "--file", p.folder+"/next.json", "--message", p.folder+"/message", "--state", ""))
	if code := next.ends(); code != 4 {
		t.Errorf("the next keeper ended with %d", code)
	}
	if m := p.told(); m.State != run.Interrupted || m.End.Reason != run.EndKeeperLost {
		t.Errorf("%+v", m)
	}
	all := p.records()
	ends := 0
	for _, r := range all {
		if r.Attrs["marker"] == "end" {
			ends++
		}
	}
	if lost := all[len(all)-2]; lost.Kind != "loss" || lost.Attrs["what"] != "batch" || lost.Attrs["fromTs"].(float64) < 1e15 {
		t.Errorf("the log does not say what may be lost: %+v", lost)
	}
	if last := all[len(all)-1]; ends != 1 || last.Attrs["state"] != "interrupted" || last.Summary != "Run ended: its keeper was lost" {
		t.Errorf("%d ends, and the log ends with %+v", ends, last)
	}
	nowhere(t, p.secrets, []string{p.folder}, append(p.all(), next), p.folder+"/keeper/tls.key", p.folder+"/guest/tls.key", p.folder+"/probe/tls.key", p.folder+"/next/tls.key")
}
