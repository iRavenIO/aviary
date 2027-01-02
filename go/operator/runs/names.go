// Package runs turns a Run into a namespace with its pods and rules, follows it to its end and removes it.
//
// The operator keeps no state of its own: what it knows is in the status of the Run and in the objects of
// the run's namespace. Every step can be done again after a crash.
package runs

import (
	"net/netip"
	"regexp"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
)

// Labels and annotations. The rule of the cluster that holds the operator (chart, `aviary-operator`)
// reads ManagedLabel, and the network rules read PartLabel.
const (
	ManagedLabel = v1alpha1.Group + "/managed"
	ManagedRun   = "true"
	PartLabel    = v1alpha1.Group + "/part"
	PartKeeper   = "keeper"
	PartAgent    = "agent"
	PartCore     = "core"
	PartRelay    = "relay"
	PartProbe    = "probe"
	// WallLabel marks a pod that reaches the link of its keeper and nothing else: the machine, and the probe that tries
	// whether this holds.
	WallLabel   = v1alpha1.Group + "/wall"
	WallMachine = "machine"
	// KernelLabel marks a pod whose program shares the kernel of the node.
	KernelLabel  = v1alpha1.Group + "/kernel"
	KernelShared = "shared"

	runNamespaceAnnotation = v1alpha1.Group + "/run-namespace"
	runNameAnnotation      = v1alpha1.Group + "/run-name"
	runUIDAnnotation       = v1alpha1.Group + "/run-uid"
	// What the operator has to know again after a crash. It may not read a Secret of a run back.
	// sharedNodeAnnotation on a keeper keeps `sharedNode` of the ClusterPolicy as it was when the run started.
	sharedNodeAnnotation  = v1alpha1.Group + "/shared-node"
	rootAnnotation        = v1alpha1.Group + "/root"
	nodesAnnotation       = v1alpha1.Group + "/nodes" // where the machine of a run at vm may stand
	keeperKeyAnnotation   = v1alpha1.Group + "/keeper-key"
	linkPinAnnotation     = v1alpha1.Group + "/link-pin"
	linkSecretAnnotation  = v1alpha1.Group + "/link-secret"
	agentPinAnnotation    = v1alpha1.Group + "/agent-pin"
	probePinAnnotation    = v1alpha1.Group + "/probe-pin"
	numberAnnotation      = v1alpha1.Group + "/keeper-number"
	agentSecretAnnotation = v1alpha1.Group + "/agent-secret"
	probeSecretAnnotation = v1alpha1.Group + "/probe-secret"
	targetsAnnotation     = v1alpha1.Group + "/wall-targets"

	finalizer  = v1alpha1.Group + "/remove-run"
	fieldOwner = "aviary-operator"
)

// Ports of the core and of a keeper.
const (
	RecordsPort = 8445 // of the core
	LinkPort    = 7443
	// SessionPort is where a keeper takes the live calls of the core, and of nobody else.
	SessionPort = 8443
	// WallPort is open at the keeper and closed for the machine. ReportsPort is for the probe alone.
	WallPort    = 7444
	ReportsPort = 7445
	// CanaryPort is closed like WallPort, and a visit there counts for nothing.
	CanaryPort = 7446
)

// Names of the objects in a run's namespace and in the system's.
const (
	keeperService   = "keeper"
	agentPod        = "agent"
	keeperPodName   = "keeper"
	probePodName    = "probe"
	keeperSecret    = "keeper-run"
	linkSecret      = "keeper-link"
	givenSecret     = "given"
	agentSecret     = "agent-link"
	probeSecret     = "probe-link"
	pullSecret      = "registry"
	placeConfig     = "place"
	coreKeysConfig  = "core-keys"
	systemRunPrefix = "run-"

	// cloneKey is the key of a private clone, among the secrets of the injector. No secret that a Run names
	// itself can have a point in its name.
	cloneKey = "files.git"
)

// Limits in time.
const (
	preparingLimit = 10 * time.Minute
	// mostStartBefore is how long after its creation a run may still start, when its request says something about that.
	mostStartBefore = 30 * 24 * time.Hour
	machineGrace    = 2 * time.Minute
	keptAfterEnd    = 24 * time.Hour
	refreshEvery    = 5 * time.Minute
	lookAgain       = 5 * time.Second
	// stuckLimit is how long a pod or a namespace may be on its way out, after its own time to end, before
	// its node counts as dead.
	stuckLimit = 5 * time.Minute
	// podLimit ends a pod when nobody else does: the longest time of a run, and an hour to begin and to end.
	podLimit = mostMinutes*time.Minute + time.Hour
	// firstKeeper is the number of the keeper that starts the program. Each later one only collects the result and
	// writes the end.
	firstKeeper = 1
	// mostKeepers is how many keepers a run gets in all. Two later ones outlast a node that is
	// drained and one that fails, and a third would most likely fail for the same reason.
	mostKeepers = 3
	// laterLimit ends a later keeper that hangs. It waits two minutes for the machine and then fetches files.
	laterLimit = time.Hour
	// maxAccesses is how many keys one run can have at a time.
	maxAccesses = 500
	// mostShown is how much of a ConfigMap of 1 MiB the description of a run may take.
	mostShown = 256 << 10
)

const namespacePrefix = "aviary-run-"

var uidForm = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// NamespaceOf gives the namespace of the run with this uid. It is empty for something that is no uid.
func NamespaceOf(uid string) string {
	if !uidForm.MatchString(uid) {
		return ""
	}
	return namespacePrefix + strings.ReplaceAll(uid, "-", "")
}

// Config is what the operator is told at its start.
type Config struct {
	// System is the namespace of the operator, the relay and the core.
	System string
	// KeeperImage holds the four programs of a keeper pod. It has a digest.
	KeeperImage string
	// Ranges are the addresses of the cluster itself: pods, services and nodes. A run never reaches them,
	// except by a GuardException.
	Ranges []netip.Prefix
	// APIServer are the addresses of the API server, also the one of its service. No exception opens them.
	APIServer []netip.Prefix
	// APITarget is the IP and port of the API server, which no machine may reach. Each run proves it.
	APITarget string
	// MaxRuns is how many runs may live at once.
	MaxRuns int
	// CheckNamespace is where the probe pods of the check for the level vm stand. Empty: no node is checked, and no
	// run gets that level.
	CheckNamespace string
	// PullLogin is the login of a private registry, as a Secret of the type kubernetes.io/dockerconfigjson has it. Each
	// namespace of a run gets a copy, for the kubelet alone. Empty: the nodes pull without it.
	PullLogin []byte
	// Agents is the folder of the agents' definitions. Empty: no agent gets a place for its files of root.
	Agents string
}
