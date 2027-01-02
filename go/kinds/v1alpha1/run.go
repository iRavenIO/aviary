package v1alpha1

import (
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Digest is a SHA-384 as the record contract writes it.
//
// +kubebuilder:validation:MaxLength=103
// +kubebuilder:validation:Pattern=`^sha384:[0-9a-f]{96}$`
type Digest string

// RunID is the id of a run in the log. It has capitals, so an object cannot have it as its name.
//
// +kubebuilder:validation:MaxLength=30
// +kubebuilder:validation:Pattern=`^run_[0-7][0-9A-HJKMNP-TV-Z]{25}$`
type RunID string

// Level says what stands between the program and the node. Nothing lowers it by itself.
//
// +kubebuilder:validation:Enum=vm;sandbox;container
type Level string

// The levels, the strongest first.
const (
	LevelVM        Level = "vm"
	LevelSandbox   Level = "sandbox"
	LevelContainer Level = "container"
)

// MachinePath is an absolute path in the machine of the run.
//
// +kubebuilder:validation:MaxLength=4096
// +kubebuilder:validation:Pattern=`^/[^\x00]*$`
// +kubebuilder:validation:XValidation:rule="!self.matches('/[.][.](/|$)')",message="no part of a path is `..`"
type MachinePath string

// Run asks for one run. Its request never changes after it was created.
//
// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:scope=Namespaced,categories=aviary
// +kubebuilder:metadata:annotations="helm.sh/resource-policy=keep"
// +kubebuilder:printcolumn:name="State",type=string,JSONPath=`.status.state`
// +kubebuilder:printcolumn:name="Level",type=string,JSONPath=`.status.level`
// +kubebuilder:printcolumn:name="Id",type=string,JSONPath=`.status.id`
// +kubebuilder:printcolumn:name="By",type=string,JSONPath=`.spec.createdBy`,priority=1
// +kubebuilder:printcolumn:name="Age",type=date,JSONPath=`.metadata.creationTimestamp`
type Run struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	// +required
	// +kubebuilder:validation:XValidation:rule="self == oldSelf || (has(self.stop) && self.stop && (!has(oldSelf.stop) || !oldSelf.stop) && self.createdBy == oldSelf.createdBy && self.interaction == oldSelf.interaction && self.life == oldSelf.life && has(self.requestDigest) == has(oldSelf.requestDigest) && (!has(self.requestDigest) || self.requestDigest == oldSelf.requestDigest) && has(self.startBefore) == has(oldSelf.startBefore) && (!has(self.startBefore) || self.startBefore == oldSelf.startBefore) && has(self.startOnce) == has(oldSelf.startOnce) && (!has(self.startOnce) || self.startOnce == oldSelf.startOnce) && has(self.title) == has(oldSelf.title) && (!has(self.title) || self.title == oldSelf.title) && has(self.idleMinutes) == has(oldSelf.idleMinutes) && (!has(self.idleMinutes) || self.idleMinutes == oldSelf.idleMinutes) && has(self.pausedStatus) == has(oldSelf.pausedStatus) && (!has(self.pausedStatus) || self.pausedStatus == oldSelf.pausedStatus) && has(self.level) == has(oldSelf.level) && (!has(self.level) || self.level == oldSelf.level) && has(self.image) == has(oldSelf.image) && (!has(self.image) || self.image == oldSelf.image) && has(self.resumes) == has(oldSelf.resumes) && (!has(self.resumes) || self.resumes == oldSelf.resumes) && has(self.line) == has(oldSelf.line) && (!has(self.line) || self.line == oldSelf.line))",message="the request of a run cannot be changed; create another run"
	Spec RunSpec `json:"spec"`
	// +optional
	Status RunStatus `json:"status,omitempty"`
}

// Line names the key of a Mac for one run, and what the run may ask that Mac for.
type Line struct {
	// Pin is the SHA-384 of the public key that the client made for this run.
	//
	// +required
	Pin Digest `json:"pin"`

	// +required
	// +listType=set
	// +kubebuilder:validation:MinItems=1
	// +kubebuilder:validation:MaxItems=3
	Channels []LineChannel `json:"channels"`

	// SSHKey is the public half of the SSH key for `sign`, without a comment. The programs of the run see it.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=12100
	// +kubebuilder:validation:Pattern=`^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh[.]com|sk-ecdsa-sha2-nistp256@openssh[.]com) [A-Za-z0-9+/]{32,}={0,2}$`
	SSHKey string `json:"sshKey,omitempty"`
}

// LineChannel is what one request to the Mac is about.
//
// +kubebuilder:validation:Enum=sign;model;files
type LineChannel string

// RunList is a list of runs.
//
// +kubebuilder:object:root=true
type RunList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []Run `json:"items"`
}

// RunSpec is the request.
//
// +kubebuilder:validation:XValidation:rule="!(self.program.kind == 'agent' && self.interaction == 'none') || (self.life == 'task' && has(self.inputs) && has(self.inputs.prompt))",message="an agent with nobody there needs a prompt and is a task"
// +kubebuilder:validation:XValidation:rule="self.program.kind != 'command' || !has(self.inputs) || !has(self.inputs.prompt)",message="a command takes no prompt"
// +kubebuilder:validation:XValidation:rule="self.life == 'session' || !has(self.idleMinutes)",message="only a session has an idle time"
// +kubebuilder:validation:XValidation:rule="self.life == 'task' || !has(self.pausedStatus)",message="only a task has a status for a pause"
type RunSpec struct {
	// CreatedBy is the name of whoever creates the object, as the API server knows it. A client writes its
	// own name here, and the admission part refuses any other.
	//
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=512
	CreatedBy string `json:"createdBy"`

	// RequestDigest is `sha384:` and the hex of the SHA-384 of the exact bytes of the body of createRun. The core signs
	// it with the keys of the run, so a client that seals a secret sees that the run is its own. A Run that was not
	// made for createRun has none, and no client seals anything to it.
	//
	// +optional
	RequestDigest Digest `json:"requestDigest,omitempty"`

	// +optional
	// +kubebuilder:validation:MaxLength=200
	Title string `json:"title,omitempty"`

	// Labels are shown to everybody who can list the run. They are not the labels of the object.
	//
	// +optional
	// +kubebuilder:validation:MaxProperties=16
	// +kubebuilder:validation:XValidation:rule="self.all(k, k.matches('^[a-z0-9]([-a-z0-9_.]{0,61}[a-z0-9])?$'))",message="a label has up to 63 small letters, digits, `-`, `_` and `.`"
	Labels map[string]LabelValue `json:"labels,omitempty"`

	// +required
	Program Program `json:"program"`

	// Interaction is `terminal`, or `none` when nobody is there and nobody is asked.
	//
	// +required
	// +kubebuilder:validation:Enum=terminal;none
	Interaction string `json:"interaction"`

	// Life is `task`, which ends with its program, or `session`.
	//
	// +required
	// +kubebuilder:validation:Enum=task;session
	Life string `json:"life"`

	// +optional
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=1440
	IdleMinutes *int32 `json:"idleMinutes,omitempty"`

	// PausedStatus is the exit status with which the program of a task says that it waits for a person. The run then
	// ends with the reason `paused`. It changes nothing else.
	//
	// +optional
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=255
	PausedStatus *int32 `json:"pausedStatus,omitempty"`

	// Level is what the run must have. Without it, `vm`. A level that the cluster lacks refuses the run.
	//
	// +optional
	Level Level `json:"level,omitempty"`

	// Image is the name of an image that the ClusterPolicy lists.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=128
	// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9._-]{0,127}$`
	Image string `json:"image,omitempty"`

	// +optional
	Inputs *Inputs `json:"inputs,omitempty"`

	// +optional
	// +listType=map
	// +listMapKey=name
	// +kubebuilder:validation:MaxItems=32
	Secrets []SecretRequest `json:"secrets,omitempty"`

	// Settings are keys of the policy contract, written with dots, and their values. The keeper checks them.
	//
	// +optional
	// +kubebuilder:validation:MaxProperties=256
	Settings map[string]apiextensionsv1.JSON `json:"settings,omitempty"`

	// Policy is the policy of the client, for example of a Mac. It can only tighten.
	//
	// +optional
	Policy *PolicyDocument `json:"policy,omitempty"`

	// +optional
	Results *ResultRequest `json:"results,omitempty"`

	// Resumes is an ended run whose saved state this one goes on from.
	//
	// +optional
	Resumes RunID `json:"resumes,omitempty"`

	// Line lets the run ask the Mac of whoever made it, over a connection that the Mac opens.
	//
	// +optional
	Line *Line `json:"line,omitempty"`

	// StartBefore is a time after which the run must not start, at most 30 days after the creation. Who made the Run can
	// then tell from its end whether its work may have run: see the failures start_expired and start_unknown. Without it a
	// run also starts when the cluster was away for long.
	//
	// +optional
	StartBefore *metav1.Time `json:"startBefore,omitempty"`
	// StartOnce is a number of the caller's own, in any form. Of all Runs of one creator with the same one, only the first
	// starts. The core keeps it for 30 days from the start, or from startBefore when that is later.
	//
	// +optional
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=128
	// +kubebuilder:validation:Pattern=`^[!-~]+$`
	StartOnce string `json:"startOnce,omitempty"`
	// Stop takes the run back before it begins. It is the one thing that changes after the creation, and only to true. The
	// operator then ends the run as `stopped`, and the object stays for a day like any other, so a repeat of the request
	// finds it. The admission part refuses it for a run that has begun: its keeper stops that one.
	//
	// +optional
	Stop bool `json:"stop,omitempty"`
}

// LabelValue is the value of a label of a run.
//
// +kubebuilder:validation:MaxLength=63
// +kubebuilder:validation:Pattern=`^([A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?)?$`
type LabelValue string

// Program is a command, or an agent with its definition.
//
// +kubebuilder:validation:XValidation:rule="self.kind == 'command' ? has(self.argv) && !has(self.agent) : has(self.agent) && !has(self.argv) && !has(self.cwd)",message="a command has argv and may have cwd; an agent has only agent"
type Program struct {
	// +required
	// +kubebuilder:validation:Enum=command;agent
	Kind string `json:"kind"`

	// Argv is the program and its arguments. No shell reads them. They are recorded in full, so never a secret.
	//
	// +optional
	// +listType=atomic
	// +kubebuilder:validation:MinItems=1
	// +kubebuilder:validation:MaxItems=4096
	Argv []Argument `json:"argv,omitempty"`

	// +optional
	CWD MachinePath `json:"cwd,omitempty"`

	// Agent is the id of an agent's definition.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9-]{0,62}$`
	Agent string `json:"agent,omitempty"`
}

// Argument is one argument of a command.
//
// +kubebuilder:validation:MaxLength=131072
// +kubebuilder:validation:Pattern=`^[^\x00]*$`
type Argument string

// Inputs are what the run waits for before it starts.
type Inputs struct {
	// Files fill the workspace. Without them it is empty.
	//
	// +optional
	Files *Files `json:"files,omitempty"`
	// +optional
	Prompt *TextInput `json:"prompt,omitempty"`
	// +optional
	Environment *TextInput `json:"environment,omitempty"`
}

// Files are an archive that the client sends, or a Git clone that the machine makes.
//
// +kubebuilder:validation:XValidation:rule="self.kind == 'archive' ? has(self.bytes) && has(self.digest) && !has(self.url) && !has(self.ref) && !has(self.kubernetesSecret) : has(self.url) && !has(self.bytes) && !has(self.digest)",message="an archive has bytes and digest; git has url and may have ref and kubernetesSecret"
// +kubebuilder:validation:XValidation:rule="self.kind == 'git' || !has(self.commit) && !has(self.depth) && !has(self.exclude)",message="commit, depth and exclude belong to a clone"
type Files struct {
	// +required
	// +kubebuilder:validation:Enum=archive;git
	Kind string `json:"kind"`
	// +optional
	// +kubebuilder:validation:Minimum=1
	Bytes int64 `json:"bytes,omitempty"`
	// +optional
	Digest Digest `json:"digest,omitempty"`
	// +optional
	// +kubebuilder:validation:MaxLength=2048
	// +kubebuilder:validation:Pattern=`^https://[^/@?#\s]+/[^@?#\s]+$`
	URL string `json:"url,omitempty"`
	// Ref is a branch, a tag or a commit.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=255
	// +kubebuilder:validation:Pattern=`^[A-Za-z0-9][A-Za-z0-9._/-]{0,254}$`
	Ref string `json:"ref,omitempty"`
	// Commit is the full name of the commit that must be there. Another one fails the run.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=64
	// +kubebuilder:validation:Pattern=`^([0-9a-f]{40}|[0-9a-f]{64})$`
	Commit string `json:"commit,omitempty"`
	// Depth is how many commits of the history come. 0 and none: all.
	//
	// +optional
	// +kubebuilder:validation:Minimum=0
	// +kubebuilder:validation:Maximum=1000
	Depth int32 `json:"depth,omitempty"`
	// Exclude are patterns of files that often hold secrets, beside the built-in ones.
	//
	// +optional
	// +listType=atomic
	// +kubebuilder:validation:MaxItems=100
	// +kubebuilder:validation:items:MinLength=1
	// +kubebuilder:validation:items:MaxLength=200
	// +kubebuilder:validation:items:Pattern=`^[^\x00-\x1f\x7f]+$`
	Exclude []string `json:"exclude,omitempty"`
	// KubernetesSecret holds `name:token` for a private repository. The Secret has to allow the host of the
	// address. The gateway adds it to the requests of the clone, and the machine never sees it.
	//
	// +optional
	KubernetesSecret *SecretKey `json:"kubernetesSecret,omitempty"`
}

// TextInput is a text that the client sends, or one in a Kubernetes Secret beside the Run.
//
// +kubebuilder:validation:XValidation:rule="has(self.kubernetesSecret) ? !has(self.bytes) && !has(self.digest) : has(self.bytes) && has(self.digest)",message="either bytes and digest, or kubernetesSecret"
type TextInput struct {
	// +optional
	// +kubebuilder:validation:Minimum=1
	Bytes int64 `json:"bytes,omitempty"`
	// +optional
	Digest Digest `json:"digest,omitempty"`
	// +optional
	KubernetesSecret *SecretKey `json:"kubernetesSecret,omitempty"`
}

// SecretKey names one value in a Kubernetes Secret in the namespace of the Run. Whoever creates the Run
// must have the right to read that Secret, and the Secret must allow the use (see AllowLabel).
type SecretKey struct {
	// +required
	// +kubebuilder:validation:MaxLength=253
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$`
	Name string `json:"name"`
	// +required
	// +kubebuilder:validation:MaxLength=253
	// +kubebuilder:validation:Pattern=`^[-._A-Za-z0-9]{1,253}$`
	Key string `json:"key"`
}

// SecretRequest names a secret and where it may go.
type SecretRequest struct {
	// +required
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[a-z][a-z0-9-]{0,62}$`
	Name string `json:"name"`
	// +required
	Use SecretUse `json:"use"`
	// Source is where the value is. Without it the client sends the value, sealed to the run.
	//
	// +optional
	Source *SecretSource `json:"source,omitempty"`
}

// SecretSource is a place that holds the value of a secret.
type SecretSource struct {
	// +required
	KubernetesSecret SecretKey `json:"kubernetesSecret"`
}

// SecretUse is a slot of an agent's definition, or a header for named hosts. A slot has a host beside it only for a model gateway,
// which the definition cannot know.
//
// +kubebuilder:validation:XValidation:rule="has(self.slot) ? has(self.choice) && (!has(self.hosts) || size(self.hosts) == 1) && !has(self.header) && !has(self.format) && !has(self.variable) : has(self.hosts) && has(self.header) && !has(self.choice)",message="either slot and choice, or hosts and header"
type SecretUse struct {
	// +optional
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9-]{0,62}$`
	Slot string `json:"slot,omitempty"`
	// +optional
	// +kubebuilder:validation:MaxLength=63
	// +kubebuilder:validation:Pattern=`^[a-z0-9][a-z0-9-]{0,62}$`
	Choice string `json:"choice,omitempty"`
	// Hosts are whole names. A pattern is refused.
	//
	// +optional
	// +listType=set
	// +kubebuilder:validation:MinItems=1
	// +kubebuilder:validation:MaxItems=32
	Hosts []Host `json:"hosts,omitempty"`
	// +optional
	// +kubebuilder:validation:MaxLength=64
	// +kubebuilder:validation:Pattern=`^[a-z0-9-]{1,64}$`
	Header string `json:"header,omitempty"`
	// Format holds `{secret}` where the value goes, for example `Bearer {secret}`.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=128
	// +kubebuilder:validation:Pattern=`^[^\r\n{}]*\{secret\}[^\r\n{}]*$`
	Format string `json:"format,omitempty"`
	// Variable is a variable of the program that gets a placeholder, never the value.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=128
	// +kubebuilder:validation:Pattern=`^[A-Za-z_][A-Za-z0-9_]{0,127}$`
	Variable string `json:"variable,omitempty"`
}

// Host is the whole name of a host, in small letters.
//
// +kubebuilder:validation:MaxLength=253
// +kubebuilder:validation:Pattern=`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$`
type Host string

// PolicyDocument is a policy file as it is.
type PolicyDocument struct {
	// Document is shorter than what the run API allows (1 MiB): an object of the cluster cannot be larger
	// than that, and a character can be four bytes.
	//
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=262144
	Document string `json:"document"`
	// +required
	SHA384 Digest `json:"sha384"`
}

// ResultRequest says what is collected at the end.
type ResultRequest struct {
	// Changes asks for the changed files and a patch. Without it, true when the run has files.
	//
	// +optional
	Changes *bool `json:"changes,omitempty"`
	// +optional
	// +listType=atomic
	// +kubebuilder:validation:MaxItems=64
	Outputs []MachinePath `json:"outputs,omitempty"`
}

// RunState is where a run is. The words are those of the run API.
//
// +kubebuilder:validation:Enum=preparing;waiting;starting;running;cut_off;ending;completed;failed;interrupted
type RunState string

// The states that the operator writes. `cut_off` is known to the keeper and the core only.
const (
	StatePreparing   RunState = "preparing"
	StateWaiting     RunState = "waiting"
	StateStarting    RunState = "starting"
	StateRunning     RunState = "running"
	StateEnding      RunState = "ending"
	StateCompleted   RunState = "completed"
	StateFailed      RunState = "failed"
	StateInterrupted RunState = "interrupted"
)

// Ended says whether nothing follows this state.
func (s RunState) Ended() bool {
	return s == StateCompleted || s == StateFailed || s == StateInterrupted
}

// EndReason says why a run ended. The words are those of the run API.
//
// +kubebuilder:validation:Enum=exited;paused;stopped;time_limit;model_call_limit;model_gateway_ceiling;idle;keeper_lost;not_supplied;not_started;machine_lost
type EndReason string

// The reasons of an end.
const (
	EndExited       EndReason = "exited"
	EndPaused       EndReason = "paused"
	EndStopped      EndReason = "stopped"
	EndTimeLimit    EndReason = "time_limit"
	EndModelCalls   EndReason = "model_call_limit"
	EndModelCeiling EndReason = "model_gateway_ceiling"
	EndIdle         EndReason = "idle"
	EndKeeperLost   EndReason = "keeper_lost"
	EndNotSupplied  EndReason = "not_supplied"
	EndNotStarted   EndReason = "not_started"
	EndMachineLost  EndReason = "machine_lost"
)

// RunStatus is what the operator knows. Only the operator can write it.
type RunStatus struct {
	// ID is the run in the log. The operator makes it once.
	//
	// +optional
	ID RunID `json:"id,omitempty"`
	// +optional
	State RunState `json:"state,omitempty"`
	// +optional
	StateSince *metav1.Time `json:"stateSince,omitempty"`
	// +optional
	StartedAt *metav1.Time `json:"startedAt,omitempty"`
	// +optional
	EndedAt *metav1.Time `json:"endedAt,omitempty"`
	// Namespace holds the pods of the run. The relay reaches the keeper under this name.
	//
	// +optional
	Namespace string `json:"namespace,omitempty"`
	// +optional
	Level Level `json:"level,omitempty"`
	// +optional
	Image *OfferedImage `json:"image,omitempty"`
	// RuntimeClass gives the level. It is empty for the usual one of the cluster.
	//
	// +optional
	RuntimeClass string `json:"runtimeClass,omitempty"`
	// MachineLostAt is when the operator first saw that the machine of the program is gone.
	//
	// +optional
	MachineLostAt *metav1.Time `json:"machineLostAt,omitempty"`
	// Keeper is the one keeper that may speak for the run.
	//
	// +optional
	Keeper *KeeperStatus `json:"keeper,omitempty"`
	// Policies are the documents the run ran under.
	//
	// +optional
	// +listType=atomic
	// +kubebuilder:validation:MaxItems=8
	Policies []PolicyRef `json:"policies,omitempty"`
	// +optional
	Log *LogHead `json:"log,omitempty"`
	// +optional
	ResultDigest Digest `json:"resultDigest,omitempty"`
	// +optional
	End *RunEnd `json:"end,omitempty"`
	// +optional
	Failure *RunFailure `json:"failure,omitempty"`
	// Conditions says what is still left to do. NamespaceRemoved is false while the namespace of a run that
	// is over has to stay. LogWhole is false when the keeper could not keep the whole log. KeeperCanStart is false, with
	// the reason, while no keeper can start.
	//
	// +optional
	// +listType=map
	// +listMapKey=type
	// +kubebuilder:validation:MaxItems=8
	Conditions []metav1.Condition `json:"conditions,omitempty"`
}

// NamespaceRemoved is the condition of a run that is over, but whose namespace could not go yet.
const NamespaceRemoved = "NamespaceRemoved"

// KeyCopied is True from the moment the operator sets out to copy the values of a run into its namespace. The
// operator may not read a Secret, so this is how it knows a copy of an earlier try for its own.
const KeyCopied = "KeyCopied"

// LogWhole is the condition of a run whose keeper ended with the word that its log has a hole. Without the condition
// nobody said so, which is no proof: that is what checking the log is for.
const LogWhole = "LogWhole"

// KeeperWord is the condition of a run whose end is the word of its first keeper, and not of the operator. It is True when
// that keeper also said that its log is whole, and False when it said that it has a hole.
const KeeperWord = "KeeperWord"

// KeeperCanStart is the condition of a run that waits for a keeper: false while something is missing without which none
// starts, and true from the start of the one that had to wait.
const KeeperCanStart = "KeeperCanStart"

// KeeperAnswers is False while the node of the keeper is silent. The run waits then: the keeper may still work, so no
// other one starts.
const KeeperAnswers = "KeeperAnswers"

// KeeperStatus names a keeper by its number and its key.
type KeeperStatus struct {
	// +required
	// +kubebuilder:validation:Minimum=1
	Number int32 `json:"number"`
	// Key is the SHA-384 of the public key with which this keeper proves itself to the core.
	//
	// +required
	Key Digest `json:"key"`
	// Node is where its pod runs. While that node is silent, nobody knows whether the keeper still works.
	//
	// +optional
	// +kubebuilder:validation:MaxLength=253
	Node string `json:"node,omitempty"`
}

// PolicyRef names a policy document.
type PolicyRef struct {
	// +required
	// +kubebuilder:validation:MaxLength=128
	ID string `json:"id"`
	// +required
	// +kubebuilder:validation:Minimum=1
	Version int64 `json:"version"`
	// +required
	// +kubebuilder:validation:MaxLength=64
	Source string `json:"source"`
	// +required
	SHA384 Digest `json:"sha384"`
}

// LogHead is the last record of a run.
type LogHead struct {
	// +required
	// +kubebuilder:validation:Minimum=1
	Seq int64 `json:"seq"`
	// +required
	Hash Digest `json:"hash"`
}

// RunEnd says how a run ended.
type RunEnd struct {
	// +required
	Reason EndReason `json:"reason"`
	// ExitStatus is what the machine reported.
	//
	// +optional
	// +kubebuilder:validation:Minimum=0
	// +kubebuilder:validation:Maximum=255
	ExitStatus *int32 `json:"exitStatus,omitempty"`
	// +optional
	// +kubebuilder:validation:MaxLength=32
	Signal string `json:"signal,omitempty"`
}

// RunFailure says why a run is `failed`.
//
// start_expired is the only one that promises that nothing of the run ran: its time to start was over, and the core had
// never let it start and never will. start_unknown says of such a run that its work may have run.
type RunFailure struct {
	// +required
	// +kubebuilder:validation:Enum=policy_refused;policy_conflict;not_offered;not_supplied;start_failed;start_expired;start_unknown;machine_lost
	Code string `json:"code"`
	// +required
	// +kubebuilder:validation:MaxLength=1024
	Message string `json:"message"`
}
