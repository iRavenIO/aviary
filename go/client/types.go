package client

import (
	"encoding/json"
	"fmt"

	"github.com/iRavenIO/aviary/go/record"
)

// Request is the body of createRun, as far as this client offers it.
type Request struct {
	Title       string            `json:"title,omitempty"`
	Labels      map[string]string `json:"labels,omitempty"`
	Program     Program           `json:"program"`
	Interaction string            `json:"interaction"`
	Life        string            `json:"life"`
	IdleMinutes int               `json:"idle_minutes,omitempty"`
	// PausedStatus is the exit status of a task that waits for a person. Its end has the reason paused.
	PausedStatus int                        `json:"paused_status,omitempty"`
	Level        string                     `json:"level,omitempty"`
	Image        string                     `json:"image,omitempty"`
	Inputs       *Inputs                    `json:"inputs,omitempty"`
	Secrets      []Secret                   `json:"secrets,omitempty"`
	Settings     map[string]json.RawMessage `json:"settings,omitempty"`
	Results      *Results                   `json:"results,omitempty"`
	Policy       *Policy                    `json:"policy,omitempty"`
	// Resumes is an ended run of the same person, whose conversation and files this one goes on with.
	Resumes string `json:"resumes,omitempty"`
	// Line lets the run ask this Mac, over a connection that the Mac opens with Client.Line.
	Line *Line `json:"line,omitempty"`
}

// Line names the key of the Mac for one run, and all that the run may ask for.
type Line struct {
	Pin      string   `json:"pin"`
	Channels []string `json:"channels"`
	// SSHKey is the public half of the key that may sign, without a comment. The programs of the run see it.
	SSHKey string `json:"ssh_key,omitempty"`
}

// Policy is the policy of the client. It can only tighten.
type Policy struct {
	Document string `json:"document"`
	SHA384   string `json:"sha384"`
}

// Program is a command, or an agent.
type Program struct {
	Kind  string   `json:"kind"`
	Argv  []string `json:"argv,omitempty"`
	CWD   string   `json:"cwd,omitempty"`
	Agent string   `json:"agent,omitempty"`
}

// Inputs says what is sent after the run was created.
type Inputs struct {
	Files       *Files `json:"files,omitempty"`
	Prompt      *Text  `json:"prompt,omitempty"`
	Environment *Text  `json:"environment,omitempty"`
}

// Files are an archive that is sent, or a clone that the machine makes.
type Files struct {
	Kind   string `json:"kind"`
	Bytes  int64  `json:"bytes,omitempty"`
	Digest string `json:"digest,omitempty"`
	URL    string `json:"url,omitempty"`
	Ref    string `json:"ref,omitempty"`
}

// Text is a text that is sent, by its size and digest.
type Text struct {
	Bytes  int64  `json:"bytes"`
	Digest string `json:"digest"`
}

// Secret names a secret and where it may go, never its value.
type Secret struct {
	Name string    `json:"name"`
	Use  SecretUse `json:"use"`
	// Source says that the value is on the cluster already. This client then sends none.
	Source *SecretSource `json:"source,omitempty"`
}

// SecretSource is the place of a value that the client does not send.
type SecretSource struct {
	KubernetesSecret KubernetesSecretKey `json:"kubernetes_secret"`
}

// KubernetesSecretKey names one value in a Kubernetes Secret beside the run.
type KubernetesSecretKey struct {
	Name string `json:"name"`
	Key  string `json:"key"`
}

// SecretUse is a slot of an agent's definition, or a header for named hosts.
type SecretUse struct {
	Slot     string   `json:"slot,omitempty"`
	Choice   string   `json:"choice,omitempty"`
	Hosts    []string `json:"hosts,omitempty"`
	Header   string   `json:"header,omitempty"`
	Format   string   `json:"format,omitempty"`
	Variable string   `json:"variable,omitempty"`
}

// Results says what is collected at the end.
type Results struct {
	Changes *bool    `json:"changes,omitempty"`
	Outputs []string `json:"outputs,omitempty"`
}

// Run is the part of a run that this client reads.
type Run struct {
	ID         string `json:"id"`
	State      string `json:"state"`
	WaitingFor *struct {
		Inputs []struct {
			Input string `json:"input"`
			State string `json:"state"`
		} `json:"inputs"`
		Secrets []struct {
			Name  string `json:"name"`
			State string `json:"state"`
		} `json:"secrets"`
	} `json:"waiting_for"`
	// Standby is nil while the program does not stand still.
	Standby *struct {
		Reason string `json:"reason"`
		Since  string `json:"since"`
	} `json:"standby"`
	End *struct {
		Reason     string `json:"reason"`
		ExitStatus *int   `json:"exit_status"`
		Signal     string `json:"signal"`
	} `json:"end"`
	Failure *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"failure"`
	// Raw is the whole answer.
	Raw json.RawMessage `json:"-"`
	// asked is the digest of the body with which this client created the run. It is empty for a run that was only read.
	asked string
}

// Ended is true when nothing more happens in the run.
func (r Run) Ended() bool { return ended(r.State) }

func ended(state string) bool {
	return state == "completed" || state == "failed" || state == "interrupted"
}

// Result is what came out of a run. Everything in it is the word of the program.
type Result struct {
	RunID       string `json:"run_id"`
	Complete    bool   `json:"complete"`
	LastMessage string `json:"last_message"`
	ErrorOutput string `json:"error_output"`
	Parts       []Part `json:"parts"`
	// Raw is the whole answer.
	Raw json.RawMessage `json:"-"`
}

// Part is one file of a result.
type Part struct {
	Part   string `json:"part"`
	Bytes  int64  `json:"bytes"`
	Digest string `json:"digest"`
	// Checkpoint is not empty when the machine was lost. The part is then what the run kept at this time.
	Checkpoint string `json:"checkpoint"`
}

// Error is an answer that is no success.
type Error struct {
	Status    int             `json:"-"`
	Code      string          `json:"code"`
	Message   string          `json:"message"`
	RequestID string          `json:"request_id"`
	Details   json.RawMessage `json:"details"`

	later bool // another try can go well
}

func (e *Error) Error() string {
	out := fmt.Sprintf("%s (%s, %d)", record.Show(e.Message), record.Show(e.Code), e.Status)
	if e.RequestID != "" {
		out += ", request " + record.Show(e.RequestID)
	}
	return out
}

// Digest gives the digest of some bytes in the form of the API.
func Digest(data []byte) string { return "sha384:" + record.DigestOf(data).SHA384 }
