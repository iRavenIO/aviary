package runs

import (
	"cmp"
	"encoding/json"
	"errors"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/operator/netcheck"
	"github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// What every keeper is told alike.
const (
	runFolder   = "/etc/aviary"
	pairFolder  = "/pairs"
	dataFolder  = "/var/lib/aviary"
	tunnelMAC   = "02:a7:1c:00:00:01"
	logBytes    = 256 << 20
	outputBytes = 4 << 20
	volumeBytes = 1 << 30 // of the volume `data`: the keeper takes the limits of uploads and results from it
	mostMinutes = 24 * 60
)

type exception struct {
	Host   string `json:"host"`
	Port   int32  `json:"port"`
	Reason string `json:"reason"`
}

// runFile is `run.json`, all that a keeper is told about its run. The form is `File` of go/keeper, which refuses a
// member it does not know. A test reads what stands here with the keeper's own reader.
type runFile struct {
	Run     run.Run         `json:"run"`
	Number  int             `json:"number"`
	Request json.RawMessage `json:"request"`
	Core    struct {
		Address     string          `json:"address"`
		Fingerprint v1alpha1.Digest `json:"fingerprint"`
		Certificate string          `json:"certificate"`
		Key         string          `json:"key"`
	} `json:"core"`
	Link struct {
		Listen      string `json:"listen"`
		Certificate string `json:"certificate"`
		Key         string `json:"key"`
		Guest       string `json:"guest"`
	} `json:"link"`
	Session struct {
		Listen string `json:"listen"`
	} `json:"session"`
	Helpers struct {
		Folder string `json:"folder"`
		Users  struct {
			Netstack int64 `json:"netstack"`
			Proxy    int64 `json:"proxy"`
			Injector int64 `json:"injector"`
			Line     int64 `json:"line,omitempty"`
		} `json:"users"`
	} `json:"helpers"`
	MAC     string         `json:"mac"`
	Walls   Walls          `json:"walls"`
	Blocked []netip.Prefix `json:"blocked"`
	// ClusterPolicy is the document of the ClusterPolicy, which the keeper folds with the one of the run.
	ClusterPolicy *run.PolicyDocument `json:"cluster_policy,omitempty"`
	// Exceptions are the services inside the blocked ranges that this run may reach, and Closed what none of them opens.
	Exceptions  []exception    `json:"guard_exceptions,omitempty"`
	Closed      []netip.Prefix `json:"closed,omitempty"`
	SharedNode  bool           `json:"shared_node,omitempty"`
	Isolation   *isolation     `json:"isolation,omitempty"`
	Root        bool           `json:"root,omitempty"`
	Folder      string         `json:"folder"`
	LogBytes    int64          `json:"log_bytes"`
	OutputBytes int64          `json:"output_bytes"`
	VolumeBytes int64          `json:"volume_bytes"`
	MostMinutes int            `json:"most_minutes"`
	PreparedAt  time.Time      `json:"prepared_at,omitzero"`
}

// described is a run in the form of the run API, as its object shows it. The limit in force and the log are not in it: only
// the keeper and the core know them.
func described(r *v1alpha1.Run, request run.Request) run.Run {
	stamp := func(t *metav1.Time) run.Time {
		if t == nil {
			return run.Time{}
		}
		return run.Time{Time: t.UTC()}
	}
	now := r.Status
	out := run.Run{
		ID: string(now.ID), Title: request.Title, Labels: request.Labels, State: run.State(now.State),
		StateSince: stamp(cmp.Or(now.StateSince, &r.CreationTimestamp)), CreatedAt: stamp(&r.CreationTimestamp),
		StartedAt: stamp(now.StartedAt), EndedAt: stamp(now.EndedAt), CreatedBy: creator(r.Spec.CreatedBy),
		Program: request.Program, Interaction: request.Interaction, Life: request.Life,
		Level: string(cmp.Or(now.Level, r.Spec.Level, v1alpha1.LevelVM)), IdleMinutes: request.IdleMinutes, Resumes: request.Resumes,
	}
	if i := now.Image; i != nil {
		out.Image = &run.Image{Name: i.Name, Digest: i.Digest}
	}
	for _, p := range now.Policies {
		out.Policies = append(out.Policies, run.PolicyRef{ID: p.ID, Version: p.Version, Source: p.Source, SHA384: string(p.SHA384)})
	}
	if e := now.End; e != nil {
		out.End = &run.End{Reason: run.EndReason(e.Reason), Signal: e.Signal}
		if e.ExitStatus != nil {
			out.End.ExitStatus = to(int(*e.ExitStatus))
		}
	}
	if f := now.Failure; f != nil {
		out.Failure = &run.Failure{Code: run.Code(f.Code), Message: f.Message}
	}
	return out
}

// newRunFile fills what is known without a key.
// keyFolder has the key of the link, which all keepers of a run have in turn.
const keyFolder = "/etc/aviary-link"

func newRunFile(cfg Config, r *v1alpha1.Run, facts Facts) (runFile, error) {
	var out runFile
	walls := facts.Walls
	request, body, err := requestOf(r.Spec)
	if err != nil {
		return out, err
	}
	out.Run = described(r, request)
	out.Run.State = run.Preparing // where every keeper begins
	out.Request, out.Number = body, firstKeeper
	// By its name, since a core that starts again has another address. The fingerprint says whether it is the core.
	out.Core.Address, out.Core.Fingerprint = hostPort("core."+cfg.System+".svc", RecordsPort), facts.Core
	out.Core.Certificate, out.Core.Key = runFolder+"/core.crt", runFolder+"/core.key"
	out.Link.Listen, out.Link.Certificate, out.Link.Key = hostPort(podIP, LinkPort), keyFolder+"/tls.crt", keyFolder+"/tls.key"
	out.Session.Listen = hostPort(podIP, SessionPort)
	out.Helpers.Folder = pairFolder
	out.Helpers.Users.Netstack, out.Helpers.Users.Proxy, out.Helpers.Users.Injector = netstackUser, proxyUser, injectorUser
	if request.Line != nil {
		out.Helpers.Users.Line = lineUser
	}
	walls.Listen, walls.Reports, walls.Every = []string{hostPort(podIP, WallPort)}, hostPort(podIP, ReportsPort), reportSeconds
	walls.Canary = hostPort(podIP, CanaryPort)
	open, err := needed(r.Spec, allowedExceptions(cfg.System, facts.Exceptions))
	if err != nil {
		return out, err
	}
	for _, e := range open {
		out.Exceptions = append(out.Exceptions, exception{string(e.Host), e.Port, e.Reason})
	}
	out.MAC, out.Walls, out.Blocked = tunnelMAC, walls, facts.Blocked
	if len(out.Exceptions) > 0 {
		out.Closed = slices.Clone(facts.Closed)
		for _, o := range walls.Others {
			for _, at := range o.Endpoints {
				if a, err := netip.ParseAddrPort(at); err == nil {
					ip := a.Addr().Unmap()
					out.Closed = append(out.Closed, netip.PrefixFrom(ip, ip.BitLen()))
				}
			}
		}
	}
	if n := len(out.Closed) + len(textsOf(r.Spec, keyBlock)); len(out.Exceptions) > 0 && n > mostClosed {
		return out, refuse("not_offered", "This run would open a service of the cluster, and %d addresses have to stay closed to it. A run takes %d at most.", n, mostClosed)
	}
	if p := facts.Policy; p != nil {
		out.ClusterPolicy = &run.PolicyDocument{Document: p.Document, SHA384: string(p.SHA384)}
	}
	out.SharedNode, out.Isolation, out.Root = facts.SharedNode, facts.Isolation, facts.Root
	out.Folder, out.LogBytes, out.OutputBytes, out.MostMinutes = dataFolder+"/run", logBytes, outputBytes, mostMinutes
	out.VolumeBytes, out.PreparedAt = volumeBytes, facts.Prepared
	return out, nil
}

// mostClosed is what the gateway takes as `closed`, less what the keeper adds by itself.
const mostClosed = 8192 - 64

const keyBlock = "run.network.blockAddresses"

func textsOf(s v1alpha1.RunSpec, key string) (out []string) {
	_ = json.Unmarshal(s.Settings[key].Raw, &out) // the keeper refuses what is no list
	return out
}

// creator puts the name that the API server knows into the form of the run API.
func creator(name string) run.Actor {
	kind := "person"
	if strings.HasPrefix(name, "system:serviceaccount:") {
		kind = "key"
	}
	return run.Actor{Kind: kind, ID: name, VouchedBy: "cluster"}
}

// requestOf gives the body of createRun that says what the Run says, held against the contract as every keeper
// does again. What the contract refuses would end the keeper without a word for a person.
func requestOf(s v1alpha1.RunSpec) (run.Request, []byte, error) {
	secret := func(k *v1alpha1.SecretKey) *run.KubernetesSecretKey {
		if k == nil {
			return nil
		}
		return &run.KubernetesSecretKey{Name: k.Name, Key: k.Key}
	}
	text := func(in *v1alpha1.TextInput) *run.TextInput {
		if in == nil {
			return nil
		}
		return &run.TextInput{Bytes: in.Bytes, Digest: string(in.Digest), KubernetesSecret: secret(in.KubernetesSecret)}
	}
	r := run.Request{
		Title: s.Title, Interaction: s.Interaction, Life: s.Life, Level: string(s.Level), Image: s.Image, Resumes: string(s.Resumes),
		Program: run.Program{Kind: s.Program.Kind, Argv: words(s.Program.Argv), Cwd: string(s.Program.CWD), Agent: s.Program.Agent},
	}
	if s.Line != nil {
		r.Line = &run.LineRequest{Pin: string(s.Line.Pin), Channels: words(s.Line.Channels), SSHKey: s.Line.SSHKey}
	}
	if s.IdleMinutes != nil {
		r.IdleMinutes = int(*s.IdleMinutes)
	}
	if s.PausedStatus != nil {
		r.PausedStatus = int(*s.PausedStatus)
	}
	if len(s.Labels) > 0 {
		r.Labels = map[string]string{}
		for k, v := range s.Labels {
			r.Labels[k] = string(v)
		}
	}
	if len(s.Settings) > 0 {
		r.Settings = map[string]any{}
		for k, v := range s.Settings {
			r.Settings[k] = json.RawMessage(v.Raw)
		}
	}
	if in := s.Inputs; in != nil {
		r.Inputs = &run.Inputs{Prompt: text(in.Prompt), Environment: text(in.Environment)}
		if f := in.Files; f != nil {
			r.Inputs.Files = &run.FilesInput{Kind: f.Kind, Bytes: f.Bytes, Digest: string(f.Digest), URL: f.URL, Ref: f.Ref,
				Commit: f.Commit, Depth: int(f.Depth), Exclude: f.Exclude, KubernetesSecret: secret(f.KubernetesSecret)}
		}
	}
	for _, w := range s.Secrets {
		one := run.SecretRequest{Name: w.Name, Use: run.SecretUse{
			Slot: w.Use.Slot, Choice: w.Use.Choice, Hosts: words(w.Use.Hosts), Header: w.Use.Header, Format: w.Use.Format, Variable: w.Use.Variable,
		}}
		if w.Source != nil {
			one.Source = &run.SecretSource{KubernetesSecret: *secret(&w.Source.KubernetesSecret)}
		}
		r.Secrets = append(r.Secrets, one)
	}
	if p := s.Policy; p != nil {
		r.Policy = &run.PolicyDocument{Document: p.Document, SHA384: string(p.SHA384)}
	}
	if w := s.Results; w != nil {
		r.Results = &run.ResultRequest{Changes: w.Changes, Outputs: words(w.Outputs)}
	}
	body, err := json.Marshal(r)
	if err != nil {
		return r, nil, refuse("start_failed", "A setting of this run is no JSON.")
	}
	if _, _, err := run.ParseRequest(body); err != nil {
		return r, nil, refuse("start_failed", "The request of this run does not fit the contract: %s", err)
	}
	return r, body, nil
}

// words gives nil for an empty list, as the member is then left out.
func words[T ~string](list []T) []string {
	var out []string
	for _, w := range list {
		out = append(out, string(w))
	}
	return out
}

// Facts are what the operator found out before it starts a keeper.
type Facts struct {
	// Address is that of the keeper's service, for the machine.
	Address string
	// Core is the fingerprint of the core's seal keys, by which the keeper knows the core.
	Core v1alpha1.Digest
	// Walls has Others and Nodes. The rest is filled in here.
	Walls Walls
	// Blocked are the addresses that no run reaches.
	Blocked []netip.Prefix
	// Exceptions of the ClusterPolicy. Those that the run needs go into its file.
	Exceptions []v1alpha1.GuardException
	// Policy is the document of the ClusterPolicy, nil when it has none.
	Policy *v1alpha1.PolicyDocument
	// Closed are the addresses that no exception opens: the API server and the nodes. SharedNode is the ClusterPolicy's.
	Closed     []netip.Prefix
	SharedNode bool
	// Given are the values for the injector, by the name of their file: the key of each secret, and name:token for a
	// private clone. Only the injector of the first keeper gets them.
	Given map[string][]byte
	// Isolation is set for a run at the level vm, and Root when the ClusterPolicy grants it root.
	Isolation *isolation
	Root      bool
	// Prepared is now, for the times of the start in the log. Zero for a later keeper, which starts nothing.
	Prepared time.Time
}

// Start is what one try to start a keeper makes: the keeper's file with its key, the keys of the two pods that connect
// to it, and the keeper pod itself. All of it is made for this try alone. A crash can leave some behind, and nobody uses
// it then.
type Start struct {
	Secrets []*corev1.Secret // of this one keeper, the machine, the probe, and the link of all keepers
	Keeper  *corev1.Pod
	// Key is the pin of the keeper, for the status of the run.
	Key v1alpha1.Digest
}

// NewStart makes a Start of a run whose level and image are chosen. It writes nothing on the cluster.
func NewStart(cfg Config, ns string, r *v1alpha1.Run, facts Facts, sharedNode bool) (out Start, err error) {
	facts.SharedNode = sharedNode
	file, err := newRunFile(cfg, r, facts)
	if err != nil {
		return out, err
	}
	// The keeper, the machine and the probe on the link, and last the key of this one keeper for the core.
	var pems [4]map[string][]byte
	var pins [4]string
	for i := range pems {
		identity, pin, err := link.NewIdentity()
		if err != nil {
			return out, err
		}
		cert, key, err := inPEM(identity)
		if err != nil {
			return out, err
		}
		pems[i], pins[i] = map[string][]byte{"tls.crt": cert, "tls.key": key}, bare(pin)
	}
	file.Link.Guest, file.Walls.Probe = pins[1], pins[2]
	own, err := ofOneKeeper(file, pems[3])
	if err != nil {
		return out, err
	}
	pems[1]["keeper-pin"] = []byte(pins[0])
	pems[1]["keeper-address"] = []byte(hostPort(facts.Address, LinkPort))
	for i, data := range []map[string][]byte{own, pems[1], pems[2], pems[0]} {
		name := []string{keeperSecret, agentSecret, probeSecret, linkSecret}[i]
		out.Secrets = append(out.Secrets, &corev1.Secret{ObjectMeta: meta(ns, name+"-"+pins[0][:12]), Immutable: to(true), Data: data})
	}
	addresses := []string{}
	for _, o := range facts.Walls.Others {
		addresses = append(addresses, o.Address)
	}
	out.Key = digestPrefix + v1alpha1.Digest(pins[3])
	out.Keeper = keeperPod(cfg, ns, r.Status.ID, out.Secrets[0].Name, out.Secrets[3].Name, firstKeeper, sharedNode)
	if r.Spec.Line != nil {
		withLine(cfg, &out.Keeper.Spec)
	}
	if len(facts.Given) > 0 {
		given := &corev1.Secret{ObjectMeta: meta(ns, givenSecret), Immutable: to(true), Data: facts.Given}
		out.Secrets = append(out.Secrets, given)
		withGiven(&out.Keeper.Spec, given.Name)
	}
	out.Keeper.Annotations = map[string]string{
		// The core knows the keeper by this key, and the machine and the probe by the one of the link.
		keeperKeyAnnotation: string(out.Key), sharedNodeAnnotation: strconv.FormatBool(facts.SharedNode), linkPinAnnotation: pins[0], agentSecretAnnotation: out.Secrets[1].Name,
		probeSecretAnnotation: out.Secrets[2].Name, targetsAnnotation: asJSON(addresses), linkSecretAnnotation: out.Secrets[3].Name,
		agentPinAnnotation: pins[1], probePinAnnotation: pins[2], numberAnnotation: strconv.Itoa(firstKeeper),
	}
	if facts.Root {
		out.Keeper.Annotations[rootAnnotation] = "true"
	}
	return out, nil
}

// ofOneKeeper is what the Secret of one keeper has: its file, and its key for the core.
func ofOneKeeper(file runFile, core map[string][]byte) (map[string][]byte, error) {
	text, err := json.Marshal(file)
	return map[string][]byte{"run.json": text, "core.crt": core["tls.crt"], "core.key": core["tls.key"]}, err
}

// kept are the annotations of a keeper that the pod of the machine has too. A later keeper is made from them, and the
// operator may not read a Secret back.
var kept = []string{linkSecretAnnotation, linkPinAnnotation, agentPinAnnotation, probePinAnnotation}

// LaterStart makes the keeper that comes after a lost one: with the next number, a new key for the core and the same key
// for the link. It has no helper, since no program runs any more.
func LaterStart(cfg Config, ns string, r *v1alpha1.Run, facts Facts, machine *corev1.Pod, number int32, sharedNode bool) (out Start, err error) {
	facts.Walls = Walls{Others: []netcheck.Confirmed{}, Nodes: []netcheck.Confirmed{}} // nothing is proven, as nothing is started
	file, err := newRunFile(cfg, r, facts)
	if err != nil {
		return out, err
	}
	was := map[string]string{}
	for _, name := range kept {
		if was[name] = machine.Annotations[name]; was[name] == "" {
			return out, errors.New("the pod of the machine does not say which key its keeper had")
		}
	}
	identity, pin, err := link.NewIdentity()
	if err != nil {
		return out, err
	}
	core := map[string][]byte{}
	if core["tls.crt"], core["tls.key"], err = inPEM(identity); err != nil {
		return out, err
	}
	file.Number, file.Link.Guest, file.Walls.Probe = int(number), was[agentPinAnnotation], was[probePinAnnotation]
	own, err := ofOneKeeper(file, core)
	if err != nil {
		return out, err
	}
	secret := &corev1.Secret{ObjectMeta: meta(ns, keeperSecret+"-"+bare(pin)[:12]), Immutable: to(true), Data: own}
	out.Secrets, out.Key = []*corev1.Secret{secret}, digestPrefix+v1alpha1.Digest(bare(pin))
	// As it was when the run started. A machine from before this was kept takes what the cluster says today.
	if started := machine.Annotations[sharedNodeAnnotation]; started != "" {
		sharedNode, was[sharedNodeAnnotation] = started == "true", started
	}
	out.Keeper = keeperPod(cfg, ns, r.Status.ID, secret.Name, was[linkSecretAnnotation], number, sharedNode)
	was[keeperKeyAnnotation], was[numberAnnotation] = string(out.Key), strconv.Itoa(int(number))
	out.Keeper.Annotations = was
	return out, nil
}
