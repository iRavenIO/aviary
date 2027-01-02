package run

import (
	"encoding/json"
	"errors"
	"slices"
	"time"
)

// The types of the contract. A test compares each with its schema in api.json. Where the contract has
// several forms of one thing, one type here holds the members of all; reading a request makes sure
// that only those of one form are set.

// Kinds of a program, of files, and of an exec.
const (
	KindCommand = "command"
	KindAgent   = "agent"
	KindArchive = "archive"
	KindGit     = "git"
	KindExec    = "exec"
	KindShell   = "shell"
)

// Interactions and lives of a run.
const (
	InteractionTerminal = "terminal"
	InteractionNone     = "none"
	LifeTask            = "task"
	LifeSession         = "session"
)

// InputName names an input of a run.
type InputName string

// The inputs of a run.
const (
	InputFiles       InputName = "files"
	InputPrompt      InputName = "prompt"
	InputEnvironment InputName = "environment"
)

// PartName names a part of a result.
type PartName string

// The parts of a result.
const (
	PartPatch   PartName = "patch"
	PartChanges PartName = "changes"
	PartOutputs PartName = "outputs"
)

const timeForm = "2006-01-02T15:04:05.000Z"

// Time is a time in the one form of the contract: UTC with milliseconds.
type Time struct{ time.Time }

func timeOf(t time.Time) Time { return Time{t.UTC().Truncate(time.Millisecond)} }

// MarshalJSON writes the time in its one form.
func (t Time) MarshalJSON() ([]byte, error) { return json.Marshal(t.UTC().Format(timeForm)) }

// UnmarshalJSON reads that form and no other.
func (t *Time) UnmarshalJSON(b []byte) error {
	var s string
	if err := json.Unmarshal(b, &s); err != nil {
		return errors.New("run: a time is not a text")
	}
	p, err := time.Parse(timeForm, s)
	if err != nil || p.Format(timeForm) != s {
		return errors.New("run: a time does not have its one form")
	}
	t.Time = p
	return nil
}

// Request is the body of createRun.
type Request struct {
	Title        string            `json:"title,omitempty"`
	Labels       map[string]string `json:"labels,omitzero"`
	Program      Program           `json:"program"`
	Interaction  string            `json:"interaction"`
	Life         string            `json:"life"`
	IdleMinutes  int               `json:"idle_minutes,omitempty"`
	PausedStatus int               `json:"paused_status,omitempty"`
	Level        string            `json:"level,omitempty"`
	Image        string            `json:"image,omitempty"`
	Inputs       *Inputs           `json:"inputs,omitempty"`
	Secrets      []SecretRequest   `json:"secrets,omitzero"`
	Settings     map[string]any    `json:"settings,omitzero"`
	Policy       *PolicyDocument   `json:"policy,omitempty"`
	Results      *ResultRequest    `json:"results,omitempty"`
	Resumes      string            `json:"resumes,omitempty"`
	Line         *LineRequest      `json:"line,omitempty"`
	NetworkRules []map[string]any  `json:"network_rules,omitzero"`
	Notify       *Notify           `json:"notify,omitempty"`
}

// LineRequest lets a run ask the Mac of its caller, over a connection that the Mac opens. Pin is the key of the Mac, and SSHKey the
// public half of the one that may sign.
type LineRequest struct {
	Pin      string   `json:"pin"`
	Channels []string `json:"channels"`
	SSHKey   string   `json:"ssh_key,omitempty"`
}

// copies says whether the folder of the run is a live copy of one of the person.
func (r Request) copies() bool { return r.Line != nil && slices.Contains(r.Line.Channels, "files") }

// Program is what a run starts: a command with Argv and Cwd, or an agent.
type Program struct {
	Kind  string   `json:"kind"`
	Argv  []string `json:"argv,omitzero"`
	Cwd   string   `json:"cwd,omitempty"`
	Agent string   `json:"agent,omitempty"`
}

// Inputs declares what a run gets.
type Inputs struct {
	Files       *FilesInput `json:"files,omitempty"`
	Prompt      *TextInput  `json:"prompt,omitempty"`
	Environment *TextInput  `json:"environment,omitempty"`
}

// FilesInput is an uploaded archive or a Git repository to clone.
type FilesInput struct {
	Kind   string `json:"kind"`
	Bytes  int64  `json:"bytes,omitempty"`
	Digest string `json:"digest,omitempty"`
	URL    string `json:"url,omitempty"`
	Ref    string `json:"ref,omitempty"`
	// Commit is the full name of the commit that must be there. Another one is a failure.
	Commit  string   `json:"commit,omitempty"`
	Depth   int      `json:"depth,omitempty"`
	Exclude []string `json:"exclude,omitempty"`
	// KubernetesSecret is the key of the clone, on a cluster.
	KubernetesSecret *KubernetesSecretKey `json:"kubernetes_secret,omitempty"`
}

// TextInput is an uploaded text or a key of a Kubernetes Secret.
type TextInput struct {
	Bytes            int64                `json:"bytes,omitempty"`
	Digest           string               `json:"digest,omitempty"`
	KubernetesSecret *KubernetesSecretKey `json:"kubernetes_secret,omitempty"`
}

// PromptInput is the content of the input prompt.
type PromptInput struct {
	Nonce string `json:"nonce"`
	Text  string `json:"text"`
}

// EnvironmentInput is the content of the input environment.
type EnvironmentInput struct {
	Nonce     string            `json:"nonce"`
	Variables map[string]string `json:"variables"`
}

// InputStatus says how much of an input has arrived. State is missing, partial or complete.
type InputStatus struct {
	Input         InputName `json:"input"`
	State         string    `json:"state"`
	ReceivedBytes int64     `json:"received_bytes"`
	Bytes         int64     `json:"bytes"`
}

// KubernetesSecretKey names one value in a Kubernetes Secret.
type KubernetesSecretKey struct {
	Name string `json:"name"`
	Key  string `json:"key"`
}

// SecretRequest names a secret and where it may go. It never holds a value.
type SecretRequest struct {
	Name   string        `json:"name"`
	Use    SecretUse     `json:"use"`
	Source *SecretSource `json:"source,omitempty"`
	// OnMac says that nobody sends the value: the Mac of the person adds it to each request, at the other end of the run's line. The
	// keeper sets it from the definition of the agent, and no request can.
	OnMac bool `json:"-"`
}

// SecretUse is a slot of an agent's definition, or hosts and a header. A slot has a host only for a model gateway.
type SecretUse struct {
	Slot     string   `json:"slot,omitempty"`
	Choice   string   `json:"choice,omitempty"`
	Hosts    []string `json:"hosts,omitzero"`
	Header   string   `json:"header,omitempty"`
	Format   string   `json:"format,omitempty"`
	Variable string   `json:"variable,omitempty"`
}

// SecretSource says that a secret is on the cluster already.
type SecretSource struct {
	KubernetesSecret KubernetesSecretKey `json:"kubernetes_secret"`
}

// SecretStatus says whether a secret is held. State is missing or held.
type SecretStatus struct {
	Name  string `json:"name"`
	State string `json:"state"`
}

// SealingKey is the key of the run's injector, signed.
type SealingKey struct {
	Statement  string             `json:"statement"`
	Signatures []SealingSignature `json:"signatures"`
}

// SealingSignature is one signature of a SealingKey.
type SealingSignature struct {
	Alg       string `json:"alg"`
	KeyID     string `json:"key_id"`
	Signature string `json:"signature"`
}

// SealedSecret is a value that only the run's injector can open.
type SealedSecret struct {
	Enc        string `json:"enc"`
	Ciphertext string `json:"ciphertext"`
}

// PolicyDocument is the policy of the client.
type PolicyDocument struct {
	Document string `json:"document"`
	SHA384   string `json:"sha384"`
}

// ResultRequest says what to collect at the end.
type ResultRequest struct {
	Changes *bool    `json:"changes,omitempty"`
	Outputs []string `json:"outputs,omitzero"`
	Push    *Push    `json:"push,omitempty"`
}

// Push is a branch to push. No place offers it.
type Push struct {
	Branch string `json:"branch"`
}

// Notify is an address to call. No place offers it.
type Notify struct {
	URL  string   `json:"url"`
	When []string `json:"when,omitzero"`
}

// Actor is who caused something, as in the record contract.
type Actor struct {
	Kind      string `json:"kind"`
	ID        string `json:"id,omitempty"`
	VouchedBy string `json:"vouched_by"`
	VoucherID string `json:"voucher_id,omitempty"`
}

// LogHead is the last record of a run's log.
type LogHead struct {
	Seq  int64  `json:"seq"`
	Hash string `json:"hash"`
}

// PolicyRef names a policy.
type PolicyRef struct {
	ID      string `json:"id"`
	Version int64  `json:"version"`
	Source  string `json:"source"`
	SHA384  string `json:"sha384"`
}

// Run is a run as the API shows it.
type Run struct {
	ID          string            `json:"id"`
	Title       string            `json:"title,omitempty"`
	Labels      map[string]string `json:"labels,omitzero"`
	State       State             `json:"state"`
	StateSince  Time              `json:"state_since"`
	CreatedAt   Time              `json:"created_at"`
	StartedAt   Time              `json:"started_at,omitzero"`
	EndedAt     Time              `json:"ended_at,omitzero"`
	CreatedBy   Actor             `json:"created_by"`
	Program     Program           `json:"program"`
	Interaction string            `json:"interaction"`
	Life        string            `json:"life"`
	Level       string            `json:"level"`
	Image       *Image            `json:"image,omitempty"`
	MaxMinutes  *int              `json:"max_minutes"`
	IdleMinutes int               `json:"idle_minutes,omitempty"`
	Resumes     string            `json:"resumes,omitempty"`
	WaitingFor  *WaitingFor       `json:"waiting_for,omitempty"`
	Standby     *Standby          `json:"standby,omitempty"`
	CutOff      *CutOff           `json:"cut_off,omitempty"`
	Policies    []PolicyRef       `json:"policies,omitzero"`
	End         *End              `json:"end,omitempty"`
	Failure     *Failure          `json:"failure,omitempty"`
	Log         *Log              `json:"log,omitempty"`
}

// Image is the image a run uses.
type Image struct {
	Name   string `json:"name"`
	Digest string `json:"digest"`
}

// WaitingFor lists what a run in the state waiting lacks.
type WaitingFor struct {
	Inputs  []InputStatus  `json:"inputs"`
	Secrets []SecretStatus `json:"secrets"`
	Until   Time           `json:"until"`
}

// Standby says why the program of a run stands still, and since when.
type Standby struct {
	Reason string `json:"reason"`
	Since  Time   `json:"since"`
}

// StandbyLine is the one reason: the run needs its Mac, and the line is broken.
const StandbyLine = "line"

// CutOff says why a run is cut off.
type CutOff struct {
	Reason CutReason `json:"reason"`
}

// End says how a run ended.
type End struct {
	Reason     EndReason `json:"reason"`
	ExitStatus *int      `json:"exit_status,omitempty"`
	Signal     string    `json:"signal,omitempty"`
}

// Failure says why a run failed.
type Failure struct {
	Code    Code           `json:"code"`
	Message string         `json:"message"`
	Details map[string]any `json:"details,omitzero"`
}

// Log names the log of a run.
type Log struct {
	DeviceID string  `json:"device_id"`
	Head     LogHead `json:"head"`
}

// ExecRequest is the body of createExec.
type ExecRequest struct {
	Kind             string            `json:"kind"`
	Argv             []string          `json:"argv,omitzero"`
	Cwd              string            `json:"cwd,omitempty"`
	User             string            `json:"user,omitempty"`
	Environment      map[string]string `json:"environment,omitzero"`
	Stdin            bool              `json:"stdin,omitempty"`
	Terminal         *TerminalSize     `json:"terminal,omitempty"`
	TimeLimitSeconds int               `json:"time_limit_seconds,omitempty"`
}

// TerminalSize is the size of a terminal.
type TerminalSize struct {
	Columns int `json:"columns"`
	Rows    int `json:"rows"`
}

// Exec is a program started beside the run's own.
type Exec struct {
	ID       string   `json:"id"`
	Kind     string   `json:"kind"`
	Argv     []string `json:"argv,omitzero"`
	Cwd      string   `json:"cwd,omitempty"`
	User     string   `json:"user,omitempty"`
	State    string   `json:"state"`
	OpenedAt Time     `json:"opened_at"`
	OpenedBy Actor    `json:"opened_by"`
	ClosedAt Time     `json:"closed_at,omitzero"`
	End      *ExecEnd `json:"end,omitempty"`
}

// ExecEnd says how an exec ended.
type ExecEnd struct {
	Reason     string       `json:"reason"`
	ExitStatus *int         `json:"exit_status,omitempty"`
	Signal     string       `json:"signal,omitempty"`
	Stdout     *StreamTotal `json:"stdout,omitempty"`
	Stderr     *StreamTotal `json:"stderr,omitempty"`
}

// StreamTotal is the size and the digest of all bytes of one stream.
type StreamTotal struct {
	Bytes  int64  `json:"bytes"`
	Digest string `json:"digest,omitempty"`
}

// MovedFile is a file that was moved in or out of the machine.
type MovedFile struct {
	Path   string `json:"path"`
	Files  int64  `json:"files,omitempty"`
	Bytes  int64  `json:"bytes"`
	Digest string `json:"digest"`
}

// Control is a control of the program and its new value.
type Control struct {
	Control string `json:"control"`
	Value   string `json:"value"`
}

// AccessRequest is something the program asked for.
type AccessRequest struct {
	ID        string   `json:"id"`
	Kind      string   `json:"kind"`
	Target    string   `json:"target"`
	Reason    string   `json:"reason,omitempty"`
	RaisedAt  Time     `json:"raised_at"`
	ExpiresAt Time     `json:"expires_at"`
	Answers   []string `json:"answers"`
}

// EventPage is one page of a run's log.
type EventPage struct {
	Events    []StoredEvent `json:"events"`
	Seals     []string      `json:"seals"`
	NextAfter *int64        `json:"next_after"`
	HeadSeq   int64         `json:"head_seq"`
}

// StoredEvent is one record of the log, byte for byte.
type StoredEvent struct {
	Seq    int64  `json:"seq"`
	Hash   string `json:"hash"`
	Record string `json:"record"`
}

// Result is what came out of a run.
type Result struct {
	RunID            string       `json:"run_id"`
	Complete         bool         `json:"complete"`
	CollectedAt      Time         `json:"collected_at"`
	FromMachine      bool         `json:"from_machine"`
	ExitStatus       *int         `json:"exit_status,omitempty"`
	IsError          *bool        `json:"is_error,omitempty"`
	LastMessage      string       `json:"last_message,omitempty"`
	LastMessageCut   bool         `json:"last_message_cut,omitempty"`
	ErrorOutput      string       `json:"error_output,omitempty"`
	RefusedToolCalls int64        `json:"refused_tool_calls,omitempty"`
	Parts            []ResultPart `json:"parts"`
}

// ResultPart is one part of a result that can be fetched.
type ResultPart struct {
	Part    PartName `json:"part"`
	Bytes   int64    `json:"bytes"`
	Digest  string   `json:"digest"`
	Changed *int64   `json:"changed,omitempty"`
	Deleted *int64   `json:"deleted,omitempty"`
	// Checkpoint is when the run kept this part, when it was not collected at the end.
	Checkpoint *Time `json:"checkpoint,omitempty"`
}

// Verdict is the answer of a check of a run's log.
type Verdict struct {
	RunID     string         `json:"run_id"`
	Valid     bool           `json:"valid"`
	Ended     bool           `json:"ended"`
	CheckedAt Time           `json:"checked_at"`
	Events    int64          `json:"events"`
	Lost      int64          `json:"lost"`
	Faults    []VerdictFault `json:"faults"`
	KeyIDs    []string       `json:"key_ids"`
	// ClosedByCore: the core wrote the end on the word of the cluster, and no keeper.
	ClosedByCore bool `json:"closed_by_core,omitempty"`
	// ResultsRemoved: somebody had the results removed before their time. They are not lost.
	ResultsRemoved *ResultsRemoved `json:"results_removed,omitempty"`
}

// ResultsRemoved says when results were removed, and by which right: creator or deleterecords.
type ResultsRemoved struct {
	RemovedAt Time   `json:"removed_at"`
	By        string `json:"by"`
}

// VerdictFault is one kind of fault a check found.
type VerdictFault struct {
	Kind   string `json:"kind"`
	Detail string `json:"detail,omitempty"`
	Seq    int64  `json:"seq,omitempty"`
	Count  int64  `json:"count"`
}

// Place says what a place offers.
type Place struct {
	Name          string           `json:"name"`
	APIVersion    string           `json:"api_version"`
	EngineVersion string           `json:"engine_version,omitempty"`
	Levels        []string         `json:"levels"`
	DefaultLevel  *string          `json:"default_level"`
	Images        []PlaceImage     `json:"images"`
	Agents        []string         `json:"agents"`
	Lives         []string         `json:"lives"`
	Interactions  []string         `json:"interactions"`
	Sizes         Sizes            `json:"sizes"`
	LiveSettings  []string         `json:"live_settings"`
	Features      map[string]Offer `json:"features"`
	Limits        PlaceLimits      `json:"limits"`
	SealKeyIDs    []string         `json:"seal_key_ids"`
}

// PlaceImage is an image a place offers.
type PlaceImage struct {
	Name          string   `json:"name"`
	Architectures []string `json:"architectures"`
}

// Sizes is the most a run can ask for.
type Sizes struct {
	MaxCPUs   int    `json:"max_cpus"`
	MaxMemory string `json:"max_memory"`
}

// Offer says whether a place has a feature, and why not.
type Offer struct {
	Offered bool   `json:"offered"`
	Reason  string `json:"reason,omitempty"`
}

// PlaceLimits are the limits of a place.
type PlaceLimits struct {
	RunsAtOnce        int   `json:"runs_at_once"`
	ExecsAtOnce       int   `json:"execs_at_once"`
	StreamsPerRun     int   `json:"streams_per_run"`
	OutputBufferBytes int64 `json:"output_buffer_bytes"`
	PartBytes         int64 `json:"part_bytes"`
	ArchiveBytes      int64 `json:"archive_bytes"`
	UnpackedBytes     int64 `json:"unpacked_bytes"`
	FileBytes         int64 `json:"file_bytes"`
	IdleMinutes       int   `json:"idle_minutes"`
	ResultDays        int   `json:"result_days"`
}

// ErrorBody is the one form of every error on the wire.
type ErrorBody struct {
	Error ErrorDetail `json:"error"`
}

// ErrorDetail is the content of an ErrorBody.
type ErrorDetail struct {
	Code      Code           `json:"code"`
	Message   string         `json:"message"`
	RequestID string         `json:"request_id"`
	Details   map[string]any `json:"details,omitzero"`
}

// AttachedFrame is the first frame of a stream.
type AttachedFrame struct {
	ExecID         string `json:"exec_id"`
	Terminal       bool   `json:"terminal"`
	Input          bool   `json:"input"`
	TerminalFilter bool   `json:"terminal_filter"`
	StdinPosition  int64  `json:"stdin_position"`
	StdoutPosition int64  `json:"stdout_position"`
	StderrPosition *int64 `json:"stderr_position,omitempty"`
}

// StateEvent says that a run is in a state.
type StateEvent struct {
	State State `json:"state"`
	Since Time  `json:"since"`
}
