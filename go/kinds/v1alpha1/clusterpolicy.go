package v1alpha1

import (
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// ClusterPolicyName is the name of the one ClusterPolicy.
const ClusterPolicyName = "aviary"

// A Kubernetes Secret that a Run may name carries AllowLabel with the value AllowUse. For a secret that
// the gateway puts into requests, HostsAnnotation lists the hosts it may go to, with commas between them.
const (
	AllowLabel      = Group + "/allow"
	AllowUse        = "use"
	HostsAnnotation = Group + "/hosts"
)

// ClusterPolicy is what the administrator of the cluster allows. There is one, named `aviary`. Without
// it no run starts.
//
// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:scope=Cluster,path=clusterpolicies,categories=aviary
// +kubebuilder:metadata:annotations="helm.sh/resource-policy=keep"
// +kubebuilder:validation:XValidation:rule="self.metadata.name == 'aviary'",message="the one ClusterPolicy is named aviary"
type ClusterPolicy struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	// +required
	Spec ClusterPolicySpec `json:"spec"`
	// +optional
	Status ClusterPolicyStatus `json:"status,omitempty"`
}

// ClusterPolicyList is a list of cluster policies.
//
// +kubebuilder:object:root=true
type ClusterPolicyList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []ClusterPolicy `json:"items"`
}

// ClusterPolicySpec is the policy and what this place offers.
type ClusterPolicySpec struct {
	// Policy is a policy document as on a Mac. The keeper of each run folds it with the others.
	//
	// +optional
	Policy *PolicyDocument `json:"policy,omitempty"`

	// Levels are the levels a run may have here. A level that is not listed is refused.
	//
	// +required
	// +listType=map
	// +listMapKey=name
	// +kubebuilder:validation:MinItems=1
	// +kubebuilder:validation:MaxItems=3
	Levels []OfferedLevel `json:"levels"`

	// SharedNode accepts that below `vm` a program shares the kernel of a node with a keeper or the core. Set
	// it only for a cluster with one node.
	//
	// +optional
	SharedNode bool `json:"sharedNode,omitempty"`

	// Root says whether a run at the level `vm` may be root in its machine. `ask`: a person answers for each run.
	// Without it, `never`. Below `vm` no run is root.
	//
	// +optional
	// +kubebuilder:validation:Enum=never;ask;allow
	Root RootMode `json:"root,omitempty"`

	// Secrets says whether a run may have a key. `sealed`: one that its client sends to the gateway of the run, which alone
	// can open it. `allow`: also one from a Kubernetes Secret, and the login of a clone. Without it, `refuse`. Set `allow`
	// only after Secrets are encrypted at rest; Aviary cannot check that.
	//
	// +optional
	// +kubebuilder:validation:Enum=refuse;sealed;allow
	Secrets SecretsMode `json:"secrets,omitempty"`

	// Images are the machines this place offers. A run without an image gets the first one whose `for` names
	// its program.
	//
	// +required
	// +listType=map
	// +listMapKey=name
	// +kubebuilder:validation:MinItems=1
	// +kubebuilder:validation:MaxItems=64
	Images []ImageOffer `json:"images"`

	// Machine is the size of the machine of a run.
	//
	// +optional
	Machine MachineSize `json:"machine,omitempty"`

	// Readers are Kubernetes names that may read ended runs of others.
	//
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=256
	Readers []Reader `json:"readers,omitempty"`

	// GuardExceptions are services inside the cluster's own ranges that a run may reach. The API server, a
	// node's own ports and the system's namespace stay closed.
	//
	// +optional
	// +listType=atomic
	// +kubebuilder:validation:MaxItems=32
	GuardExceptions []GuardException `json:"guardExceptions,omitempty"`

	// OutsideTarget is an address of the internet on which somebody listens, as IP and port, for example a server of your
	// own. Each run proves that its machine does not reach it. The chart opens the operator's way there from the same value (clusterPolicy.outsideTarget), and
	// nothing is sent there but the beginning of a connection.
	//
	// +required
	// +kubebuilder:validation:MaxLength=64
	// +kubebuilder:validation:Pattern=`^([0-9]{1,3}([.][0-9]{1,3}){3}|\[[0-9a-fA-F:.]+\]):[1-9][0-9]{0,4}$`
	OutsideTarget string `json:"outsideTarget"`
}

// RootMode says whether root can be had in the machine of a run.
type RootMode string

// The modes of root.
const (
	RootNever RootMode = "never"
	RootAsk   RootMode = "ask"
	RootAllow RootMode = "allow"
)

// SecretsMode says which keys a run may have.
type SecretsMode string

// The modes of secrets.
const (
	SecretsRefuse SecretsMode = "refuse"
	SecretsSealed SecretsMode = "sealed"
	SecretsAllow  SecretsMode = "allow"
)

// AllowsSecrets is true for the word `allow` and for nothing else.
func (s ClusterPolicySpec) AllowsSecrets() bool { return s.Secrets == SecretsAllow }

// AllowsSealed says whether a client may send a key that only the gateway of its run can open.
func (s ClusterPolicySpec) AllowsSealed() bool {
	return s.Secrets == SecretsSealed || s.Secrets == SecretsAllow
}

// OfferedLevel is a level and the RuntimeClass that gives it.
//
// +kubebuilder:validation:XValidation:rule="self.name == 'container' || has(self.runtimeClass)",message="vm and sandbox need a runtimeClass"
type OfferedLevel struct {
	// +required
	Name Level `json:"name"`
	// +optional
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=253
	RuntimeClass string `json:"runtimeClass,omitempty"`
}

// ImageOffer is an image, its digest and what it is for.
type ImageOffer struct {
	// +required
	// +kubebuilder:validation:MaxLength=128
	// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9._-]{0,127}$`
	Name string `json:"name"`
	// Reference is a repository with a digest. A tag alone is refused.
	//
	// +required
	// +kubebuilder:validation:MaxLength=512
	// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$`
	Reference string `json:"reference"`
	// For lists the ids of agents, and `command`.
	//
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=32
	For []ProgramName `json:"for,omitempty"`
	// Architectures lists the processors that the image has, as a node names its own: `amd64`, `arm64`. At the
	// level `vm` an image without it is refused.
	//
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=4
	Architectures []Architecture `json:"architectures,omitempty"`
}

// Architecture is the name of a processor as a node gives it.
//
// +kubebuilder:validation:Enum=amd64;arm64
type Architecture string

// NodeReport is what the operator found about one node for the level `vm`.
type NodeReport struct {
	// +required
	// +kubebuilder:validation:MaxLength=253
	Node string `json:"node"`
	// +optional
	// +kubebuilder:validation:MaxLength=253
	RuntimeClass string `json:"runtimeClass,omitempty"`
	// Time is when the node was looked at.
	//
	// +required
	Time metav1.Time `json:"time"`
	// +required
	Ready bool `json:"ready"`
	// Reason says in plain words why the node did not pass, or what was seen.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=512
	Reason string `json:"reason,omitempty"`
	// Kernel is the release of the kernel that a pod of the class saw, NodeKernel the one of the node.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=128
	Kernel string `json:"kernel,omitempty"`
	// +optional
	// +kubebuilder:validation:MaxLength=128
	NodeKernel string `json:"nodeKernel,omitempty"`
	// BootID is the one of the node when it was looked at. A node with another one is looked at again.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=64
	BootID string `json:"bootID,omitempty"`
	// +optional
	// +kubebuilder:validation:MaxLength=32
	Architecture string `json:"architecture,omitempty"`
}

// ProgramName is the id of an agent's definition, or `command`.
//
// +kubebuilder:validation:MaxLength=63
// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9-]{0,62}$`
type ProgramName string

// MachineSize is what the pod of a program gets.
type MachineSize struct {
	// +optional
	// +kubebuilder:default="2"
	CPU resource.Quantity `json:"cpu,omitempty"`
	// +optional
	// +kubebuilder:default="4Gi"
	Memory resource.Quantity `json:"memory,omitempty"`
	// +optional
	// +kubebuilder:default="20Gi"
	Disk resource.Quantity `json:"disk,omitempty"`
}

// Reader is the name of a person or an account, as the API server knows it.
//
// +kubebuilder:validation:MinLength=1
// +kubebuilder:validation:MaxLength=512
type Reader string

// GuardException is one host and one port. It is a name and no address, and never the API server or a
// service of the system.
type GuardException struct {
	// +required
	// +kubebuilder:validation:XValidation:rule="!('.' + self + '.').contains('.aviary-system.') && !('.' + self + '.').contains('.kubernetes.default.')",message="the API server and aviary-system stay closed"
	// +kubebuilder:validation:XValidation:rule="!self.matches('[.][0-9][a-z0-9-]*$')",message="an exception is the name of a host and no address"
	Host Host `json:"host"`
	// +required
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=65535
	Port int32 `json:"port"`
	// Reason says why runs may reach it. The record of a run that uses it has it.
	//
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=256
	Reason string `json:"reason"`
}

// OfferedImage is an image as a run got it.
type OfferedImage struct {
	// +required
	// +kubebuilder:validation:MaxLength=128
	Name string `json:"name"`
	// +required
	// +kubebuilder:validation:Pattern=`^sha256:[0-9a-f]{64}$`
	Digest string `json:"digest"`
	// Reference is the repository with the digest, as the ClusterPolicy had it when the run was prepared.
	//
	// +required
	// +kubebuilder:validation:MaxLength=512
	Reference string `json:"reference"`
	// Architectures are those the ClusterPolicy named for the image then.
	//
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=4
	Architectures []Architecture `json:"architectures,omitempty"`
}

// ClusterPolicyStatus is what a client reads to learn what the place offers.
type ClusterPolicyStatus struct {
	// Levels are those of the spec whose RuntimeClass is there.
	//
	// +optional
	// +listType=set
	// +kubebuilder:validation:MaxItems=3
	Levels []Level `json:"levels,omitempty"`

	// Nodes is what was found about each node for the level `vm`, when the policy offers it.
	//
	// +optional
	// +listType=map
	// +listMapKey=node
	// +kubebuilder:validation:MaxItems=64
	Nodes []NodeReport `json:"nodes,omitempty"`

	// MaxRuns is how many runs may live at once.
	//
	// +optional
	MaxRuns int32 `json:"maxRuns,omitempty"`

	// CoreKeys are the fingerprints of the keys with which the core seals. A person confirms them once.
	//
	// +optional
	// +listType=map
	// +listMapKey=alg
	// +kubebuilder:validation:MaxItems=2
	CoreKeys []CoreKey `json:"coreKeys,omitempty"`

	// CoreFingerprint stands for both keys together. This is what a client pins for the place.
	//
	// +optional
	CoreFingerprint Digest `json:"coreFingerprint,omitempty"`
}

// CoreKey is the fingerprint of one key of the core.
type CoreKey struct {
	// +required
	// +kubebuilder:validation:Enum=ML-DSA-87;ECDSA-P384-SHA384
	Alg string `json:"alg"`
	// +required
	KeyID Digest `json:"keyId"`
}
