package runs

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/agentdef"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	contract "github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// The users of a keeper pod. Each container has its own. Each folder that holds a socket is mounted in the
// two containers that use it, and they ask for the user at the other end.
const (
	keeperUser int64 = 10000 + iota
	netstackUser
	proxyUser
	injectorUser
	probeUser // in a pod of its own
	lineUser  // only in a run with a line to a Mac
)

// linkFolder is where the guest program looks (guest/linux/internal/pod, LinkFolder).
const linkFolder = "/run/aviary/link"

func to[T any](v T) *T { return &v }

func keeperServiceOf(ns string) *corev1.Service {
	return &corev1.Service{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Service"},
		ObjectMeta: meta(ns, keeperService),
		Spec: corev1.ServiceSpec{
			Selector: map[string]string{PartLabel: PartKeeper},
			Ports: []corev1.ServicePort{
				{Name: "link", Port: LinkPort, TargetPort: intstr.FromInt32(LinkPort), Protocol: corev1.ProtocolTCP},
				{Name: "session", Port: SessionPort, TargetPort: intstr.FromInt32(SessionPort), Protocol: corev1.ProtocolTCP},
			},
			// The machine connects while the keeper is still at its beginning.
			PublishNotReadyAddresses: true,
		},
	}
}

func closedIn(user int64) *corev1.SecurityContext {
	return &corev1.SecurityContext{
		RunAsUser: to(user), RunAsGroup: to(user),
		ReadOnlyRootFilesystem: to(true), AllowPrivilegeEscalation: to(false), Privileged: to(false),
		Capabilities: &corev1.Capabilities{Drop: []corev1.Capability{"ALL"}},
	}
}

// closedPod holds for every container of a pod that is not the machine.
func closedPod() *corev1.PodSecurityContext {
	return &corev1.PodSecurityContext{
		RunAsNonRoot: to(true), SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault},
	}
}

func fromSecret(name, object string, mode int32) corev1.Volume {
	return corev1.Volume{Name: name, VolumeSource: corev1.VolumeSource{
		Secret: &corev1.SecretVolumeSource{SecretName: object, DefaultMode: to(mode)},
	}}
}

func empty(name, size string, medium corev1.StorageMedium) corev1.Volume {
	return corev1.Volume{Name: name, VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{
		SizeLimit: to(resource.MustParse(size)), Medium: medium,
	}}}
}

func read(name, path string) corev1.VolumeMount {
	return corev1.VolumeMount{Name: name, MountPath: path, ReadOnly: true}
}

func write(name, path string) corev1.VolumeMount {
	return corev1.VolumeMount{Name: name, MountPath: path}
}

// size gives what a container gets and the most it may take, of the processor, the memory and the disk.
func size(cpu, mostCPU, memory, mostMemory, disk, mostDisk string) corev1.ResourceRequirements {
	list := func(cpu, memory, disk string) corev1.ResourceList {
		return corev1.ResourceList{
			corev1.ResourceCPU: resource.MustParse(cpu), corev1.ResourceMemory: resource.MustParse(memory),
			corev1.ResourceEphemeralStorage: resource.MustParse(disk),
		}
	}
	return corev1.ResourceRequirements{Requests: list(cpu, memory, disk), Limits: list(mostCPU, mostMemory, mostDisk)}
}

// asked is a probe that starts one of our own programs in its container. It exits with 0 for yes.
func asked(every int32, command ...string) *corev1.Probe {
	return &corev1.Probe{
		ProbeHandler:  corev1.ProbeHandler{Exec: &corev1.ExecAction{Command: command}},
		PeriodSeconds: every, TimeoutSeconds: 5,
	}
}

// probes gives a container the two questions that its program answers. The time to start is longer than preparingLimit, so
// that the operator and not the kubelet ends a run that does not begin. A no to the second one ends nothing.
func probes(c *corev1.Container, command ...string) {
	c.StartupProbe = asked(2, append(slices.Clone(command), "started")...)
	c.StartupProbe.FailureThreshold = int32(preparingLimit/time.Second)/2 + 60
	c.ReadinessProbe = asked(5, append(slices.Clone(command), "ready")...)
}

// awayFrom keeps a pod from every node that has a pod of one of these terms.
func awayFrom(terms ...corev1.PodAffinityTerm) *corev1.Affinity {
	return &corev1.Affinity{PodAntiAffinity: &corev1.PodAntiAffinity{RequiredDuringSchedulingIgnoredDuringExecution: terms}}
}

// podsOfRuns are the pods with a label in the namespaces of runs. Anybody can put our labels on pods of his
// own, and those must not keep a run from a node.
func podsOfRuns(label, value string) corev1.PodAffinityTerm {
	return corev1.PodAffinityTerm{
		LabelSelector:     &metav1.LabelSelector{MatchLabels: map[string]string{label: value}},
		NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{ManagedLabel: ManagedRun}},
		TopologyKey:       corev1.LabelHostname,
	}
}

func coreIn(system string) corev1.PodAffinityTerm {
	return corev1.PodAffinityTerm{LabelSelector: part(PartCore), Namespaces: []string{system}, TopologyKey: corev1.LabelHostname}
}

// The folders with the sockets, each named after the two that share it (gateway/internal/pairsock).
var pairs = []string{"keeper-netstack", "keeper-proxy", "keeper-injector", "netstack-proxy", "proxy-injector"}

// keeperPod is the ordinary pod that drives one run, as in deploy/pod/keeper-pod.yaml. No container of it has a token of
// the API server, and no helper sees run.json or a key.
func keeperPod(cfg Config, ns string, id v1alpha1.RunID, secret, linkKey string, number int32, sharedNode bool) *corev1.Pod {
	pod := &corev1.Pod{ObjectMeta: meta(ns, keeperPodName)}
	pod.Labels = map[string]string{PartLabel: PartKeeper}
	container := func(name, program string, user int64, res corev1.ResourceRequirements, args ...string) corev1.Container {
		c := corev1.Container{
			Name: name, Image: cfg.KeeperImage, Command: []string{"/usr/local/bin/" + program}, Args: args,
			SecurityContext: closedIn(user), Resources: res,
		}
		for _, p := range pairs {
			if a, b, _ := strings.Cut(p, "-"); a == name || b == name {
				c.VolumeMounts = append(c.VolumeMounts, write(p, pairFolder+"/"+p))
			}
		}
		return c
	}
	helper := func(name, program string, user int64, args ...string) corev1.Container {
		return container(name, program, user, size("50m", "1", "64Mi", "256Mi", "16Mi", "64Mi"),
			append([]string{"--pair-dir", pairFolder, "--keeper-uid", strconv.FormatInt(keeperUser, 10)}, args...)...)
	}
	netstackUID, proxyUID, injectorUID := strconv.FormatInt(netstackUser, 10), strconv.FormatInt(proxyUser, 10), strconv.FormatInt(injectorUser, 10)

	keeper := container(PartKeeper, "aviary-keeper", keeperUser, size("50m", "1", "64Mi", "256Mi", "64Mi", "1Gi"),
		"run", "--file", runFolder+"/run.json", "--message", corev1.TerminationMessagePathDefault)
	keeper.Env = []corev1.EnvVar{{Name: "POD_IP", ValueFrom: &corev1.EnvVarSource{FieldRef: &corev1.ObjectFieldSelector{FieldPath: "status.podIP"}}}}
	keeper.Ports = []corev1.ContainerPort{{Name: "link", ContainerPort: LinkPort}, {Name: "wall", ContainerPort: WallPort}, {Name: "reports", ContainerPort: ReportsPort}}
	probes(&keeper, "/usr/local/bin/aviary-keeper", "health")
	keeper.VolumeMounts = append(keeper.VolumeMounts, read("run", runFolder), read("link", keyFolder), write("data", dataFolder))

	// It holds its own node against the one of the machine.
	keeper.Env = append(keeper.Env, hostIP())
	pod.Spec = corev1.PodSpec{
		Containers: []corev1.Container{
			keeper,
			helper("netstack", "av-netstack", netstackUser, "--proxy-uid", proxyUID, "--mac", tunnelMAC),
			helper("proxy", "av-proxy", proxyUser, "--netstack-uid", netstackUID, "--injector-uid", injectorUID,
				"--rules", "/usr/local/share/aviary/rules", "--run-id", string(id)),
			helper("injector", "av-injector", injectorUser, "--proxy-uid", proxyUID, "--run-id", string(id)),
		},
		Volumes:         []corev1.Volume{fromSecret("run", secret, 0o444), fromSecret("link", linkKey, 0o444), empty("data", strconv.Itoa(volumeBytes), corev1.StorageMediumDefault)},
		SecurityContext: closedPod(),
		// Time to collect the result and to write the end after somebody deleted the Run.
		TerminationGracePeriodSeconds: to(int64(contract.KeeperGrace / time.Second)),
	}
	for _, p := range pairs {
		pod.Spec.Volumes = append(pod.Spec.Volumes, empty(p, "1Mi", corev1.StorageMediumMemory))
	}
	quiet(cfg, &pod.Spec)
	if number > firstKeeper {
		// It talks to the machine and the core only. aviary-keeper answers no question about its health then.
		keeper.StartupProbe, keeper.ReadinessProbe = nil, nil
		keeper.VolumeMounts = keeper.VolumeMounts[len(keeper.VolumeMounts)-3:]
		pod.Spec.Containers, pod.Spec.Volumes = []corev1.Container{keeper}, pod.Spec.Volumes[:3]
		pod.Spec.ActiveDeadlineSeconds = to(int64(laterLimit / time.Second))
	}
	if !sharedNode {
		pod.Spec.Affinity = awayFrom(podsOfRuns(KernelLabel, KernelShared))
		// The container of a run never comes to a node of a keeper or of the core. So a keeper goes there first, or it could take
		// the last node that its own run needs.
		pod.Spec.Affinity.PodAffinity = &corev1.PodAffinity{PreferredDuringSchedulingIgnoredDuringExecution: []corev1.WeightedPodAffinityTerm{
			{Weight: 100, PodAffinityTerm: podsOfRuns(PartLabel, PartKeeper)}, {Weight: 100, PodAffinityTerm: coreIn(cfg.System)},
		}}
	}
	return pod
}

// givenFolder has the values for the injector: a file for each secret, and cloneKey for a private clone.
const givenFolder = "/etc/aviary-given"

// withGiven gives the injector of a keeper pod the values. No other container has them. A pod with them keeps every
// container of a run that shares a kernel off its node, also where sharedNode lets other keepers stand beside one.
func withGiven(s *corev1.PodSpec, secret string) {
	s.Affinity = awayFrom(podsOfRuns(KernelLabel, KernelShared))
	s.Volumes = append(s.Volumes, fromSecret("given", secret, 0o444))
	for i := range s.Containers {
		if c := &s.Containers[i]; c.Name == "injector" {
			c.Args = append(c.Args, "--given", givenFolder)
			c.VolumeMounts = append(c.VolumeMounts, read("given", givenFolder))
		}
	}
}

// withLine puts av-line beside a keeper, with a folder that it shares with the keeper and one with the injector (docs/adr/0025).
func withLine(cfg Config, s *corev1.PodSpec) {
	const withKeeper, withInjector = "keeper-line", "injector-line"
	for i := range s.Containers {
		switch c := &s.Containers[i]; c.Name {
		case PartKeeper:
			c.VolumeMounts = append(c.VolumeMounts, write(withKeeper, pairFolder+"/"+withKeeper))
		case "injector": // the calls to the model that the Mac makes
			c.VolumeMounts = append(c.VolumeMounts, write(withInjector, pairFolder+"/"+withInjector))
			c.Args = append(c.Args, "--line-uid", strconv.FormatInt(lineUser, 10))
		}
	}
	for _, pair := range []string{withKeeper, withInjector} {
		s.Volumes = append(s.Volumes, empty(pair, "1Mi", corev1.StorageMediumMemory))
	}
	s.Containers = append(s.Containers, corev1.Container{
		Name: "line", Image: cfg.KeeperImage, Command: []string{"/usr/local/bin/av-line"},
		Args:            []string{"--pair-dir", pairFolder, "--keeper-uid", strconv.FormatInt(keeperUser, 10), "--injector-uid", strconv.FormatInt(injectorUser, 10)},
		SecurityContext: closedIn(lineUser), Resources: size("10m", "500m", "32Mi", "256Mi", "16Mi", "64Mi"),
		VolumeMounts: []corev1.VolumeMount{write(withKeeper, pairFolder+"/"+withKeeper), write(withInjector, pairFolder+"/"+withInjector)},
	})
}

// pullSecretOf is the copy of the registry's login in a namespace of a run. No pod mounts it.
func pullSecretOf(cfg Config, ns string) *corev1.Secret {
	return &corev1.Secret{ObjectMeta: meta(ns, pullSecret), Type: corev1.SecretTypeDockerConfigJson, Immutable: to(true),
		Data: map[string][]byte{corev1.DockerConfigJsonKey: cfg.PullLogin}}
}

// quiet is what every pod of a run has: it is never started again, and it learns nothing of the cluster. The cluster
// ends it when its keeper cannot.
func quiet(cfg Config, s *corev1.PodSpec) {
	if len(cfg.PullLogin) > 0 {
		s.ImagePullSecrets = []corev1.LocalObjectReference{{Name: pullSecret}}
	}
	s.RestartPolicy = corev1.RestartPolicyNever
	s.AutomountServiceAccountToken = to(false)
	s.EnableServiceLinks = to(false)
	s.ActiveDeadlineSeconds = to(int64(podLimit / time.Second))
}

// AgentPod is the machine of the program, as in deploy/pod/agent-pod.yaml. The program itself, its arguments and its
// files come over the link, so none of them is in the description of the pod. Each of folders is a place below /etc for the
// files that belong to root and come with the agent. The guest program takes it out of everybody's hands.
func AgentPod(cfg Config, keeper *corev1.Pod, run v1alpha1.RunStatus, spec v1alpha1.ClusterPolicySpec, nodes []string, folders ...string) *corev1.Pod {
	pod := &corev1.Pod{ObjectMeta: meta(keeper.Namespace, agentPod)}
	pod.Labels = map[string]string{PartLabel: PartAgent, WallLabel: WallMachine}
	pod.Annotations = map[string]string{}
	for _, name := range kept {
		pod.Annotations[name] = keeper.Annotations[name]
	}
	// The machine carries it to a later keeper, which must be able to stand where the first one could.
	if was := keeper.Annotations[sharedNodeAnnotation]; was != "" {
		pod.Annotations[sharedNodeAnnotation] = was
	}
	limits := corev1.ResourceList{
		corev1.ResourceCPU:              orElse(spec.Machine.CPU, "2"),
		corev1.ResourceMemory:           orElse(spec.Machine.Memory, "4Gi"),
		corev1.ResourceEphemeralStorage: orElse(spec.Machine.Disk, "20Gi"),
	}
	// The limit of the pod holds for all its folders together.
	disk := limits[corev1.ResourceEphemeralStorage]
	machine := closedIn(0)
	// What the guest program needs for the tunnel and to start the program as another user. The
	// program gets none of them.
	machine.Capabilities.Add = []corev1.Capability{"NET_ADMIN", "MKNOD", "SETUID", "SETGID"}
	// Root in a machine that is a VM of its own: what a package manager needs, and a file system it can write. Never
	// privileged, never anything of the node.
	if run.Level == v1alpha1.LevelVM && keeper.Annotations[rootAnnotation] == "true" {
		machine.Capabilities.Add = append(machine.Capabilities.Add, "CHOWN", "DAC_OVERRIDE", "FOWNER", "FSETID", "SETFCAP", "KILL", "SETPCAP")
		machine.ReadOnlyRootFilesystem = to(false)
	}
	pod.Spec = corev1.PodSpec{
		Containers: []corev1.Container{{
			Name: PartAgent, Image: run.Image.Reference, Args: []string{"--pod"}, Env: []corev1.EnvVar{hostIP()},
			Resources: corev1.ResourceRequirements{Limits: limits, Requests: limits}, SecurityContext: machine,
			VolumeMounts: []corev1.VolumeMount{
				read("link", linkFolder), write("workspace", "/workspace"), write("home", "/home/agent"), write("tmp", "/tmp"), write("run", "/run"),
				// The guest puts the certificate authority of the run here, and update-ca-certificates fills the second.
				write("authority", "/usr/local/share/ca-certificates"), write("certs", "/etc/ssl/certs"),
			},
		}},
		Volumes: []corev1.Volume{
			// The program runs as another user than the guest program, and must not read the key.
			fromSecret("link", keeper.Annotations[agentSecretAnnotation], 0o400),
			empty("workspace", disk.String(), corev1.StorageMediumDefault), empty("home", disk.String(), corev1.StorageMediumDefault),
			empty("tmp", "1Gi", corev1.StorageMediumDefault), empty("run", "64Mi", corev1.StorageMediumMemory),
			empty("authority", "1Mi", corev1.StorageMediumDefault), empty("certs", "16Mi", corev1.StorageMediumDefault),
		},
		// The resolver of the tunnel. The one of the cluster is out of reach.
		DNSPolicy: corev1.DNSNone, DNSConfig: &corev1.PodDNSConfig{Nameservers: []string{"192.168.127.1"}},
		SecurityContext: &corev1.PodSecurityContext{
			SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault},
		},
		TerminationGracePeriodSeconds: to(int64(15)),
	}
	for i, path := range folders {
		name := fmt.Sprint("agent-", i)
		pod.Spec.Volumes = append(pod.Spec.Volumes, empty(name, "1Mi", corev1.StorageMediumDefault))
		pod.Spec.Containers[0].VolumeMounts = append(pod.Spec.Containers[0].VolumeMounts, write(name, path))
	}
	// A kubelet's probe starts a program of the image with every right of the container. Root can change that
	// program, so a run as root has none: the keeper's link is its sign of life, and the status of the Run, which is
	// a hint only, says `running` from the start of the container on.
	if machine.ReadOnlyRootFilesystem == nil || *machine.ReadOnlyRootFilesystem {
		probes(&pod.Spec.Containers[0], "/usr/local/libexec/aviary-guest", "probe")
	}
	quiet(cfg, &pod.Spec)
	if run.RuntimeClass != "" {
		pod.Spec.RuntimeClassName = to(run.RuntimeClass)
	}
	if run.Level == v1alpha1.LevelVM {
		pod.Spec.Affinity = onlyOn(nodes)
	} else {
		pod.Labels[KernelLabel] = KernelShared
		if !spec.SharedNode {
			pod.Spec.Affinity = awayFrom(podsOfRuns(PartLabel, PartKeeper), coreIn(cfg.System))
		}
	}
	return pod
}

// foldersOf reads which folders of root the agent of a run needs. The keeper refuses an agent that is not known here.
func foldersOf(definitions string, p v1alpha1.Program) ([]string, error) {
	if definitions == "" || p.Agent == "" || !agentName.MatchString(p.Agent) {
		return nil, nil
	}
	data, err := os.ReadFile(filepath.Join(definitions, p.Agent+".json"))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	d, err := agentdef.Read(data)
	if err != nil {
		return nil, err
	}
	return d.RootFolders(), nil
}

var agentName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,63}$`)

func orElse(q resource.Quantity, other string) resource.Quantity {
	if q.IsZero() {
		return resource.MustParse(other)
	}
	return q
}
