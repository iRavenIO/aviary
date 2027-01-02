// Package remote is the work of av-remote: the client of a cluster's runs for the daemon of a Mac. SPEC.md has the protocol.
package remote

import (
	"encoding/binary"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"io"
	"sync"

	"github.com/iRavenIO/aviary/go/client"
)

const (
	version = 1
	// mostFrame is the largest message, without the four bytes of its length.
	mostFrame = 1 << 20
	// window is how much of one stream may be on its way to the daemon before it says what it has taken.
	window = 1 << 20
	// mostTyped is how much input may wait for the program. A place takes no more at once.
	mostTyped = 256 << 10
	// mostOpen is how many requests are open at one time.
	mostOpen = 64
	// A core takes 16 connections with one key at one time (go/core/session). A stream keeps one, a request that moves a file
	// or a log needs one, and 4 are for all short calls. The place would let the next one wait and say nothing.
	mostStreams = 10
	mostLong    = 12
	// mostLog is the largest log that is checked.
	mostLog = 1 << 30
)

// envelope is every message, both ways. ID is the number that the daemon gave a request.
type envelope struct {
	Version int            `json:"version"`
	Type    string         `json:"type"`
	ID      uint64         `json:"id"`
	Body    jsontext.Value `json:"body"`
}

// Messages of the daemon.
type (
	place struct {
		Server      string `json:"server,omitempty"`
		Relay       string `json:"relay,omitempty"`
		CA          string `json:"ca,omitempty"`
		Fingerprint string `json:"fingerprint"`
		Identity    string `json:"identity"`
		CreatedBy   string `json:"created_by,omitempty"`
		API         string `json:"api,omitempty"`
		Namespace   string `json:"namespace,omitempty"`
	}
	open struct {
		Place place  `json:"place"`
		Key   string `json:"key,omitempty"`
		Token string `json:"token,omitempty"`
	}
	token struct {
		Token string `json:"token"`
	}
	create struct {
		Request jsontext.Value `json:"request"`
		Key     string         `json:"key"`
	}
	aRun struct {
		Run string `json:"run"`
	}
	input struct {
		Run  string `json:"run"`
		Name string `json:"name"`
		Data []byte `json:"data,omitempty"`
		File string `json:"file,omitempty"`
	}
	secret struct {
		Name  string           `json:"name"`
		Use   client.SecretUse `json:"use"`
		Value []byte           `json:"value"`
	}
	secrets struct {
		Run           string   `json:"run"`
		RequestDigest string   `json:"request_digest"`
		Secrets       []secret `json:"secrets"`
	}
	list struct {
		After  string   `json:"after,omitempty"`
		Limit  int      `json:"limit"`
		States []string `json:"states,omitempty"`
	}
	follow struct {
		Run   string `json:"run"`
		After int64  `json:"after"`
		Head  string `json:"head,omitempty"`
	}
	attach struct {
		Run    string `json:"run"`
		Exec   string `json:"exec"`
		Stdout uint64 `json:"stdout_position"`
		Stderr uint64 `json:"stderr_position"`
	}
	taken struct {
		Event    int64  `json:"event,omitzero"`
		Stream   int    `json:"stream,omitzero"`
		Position uint64 `json:"position,omitzero"`
	}
	typed struct {
		Data []byte `json:"data"`
	}
	resize struct {
		Columns uint16 `json:"columns"`
		Rows    uint16 `json:"rows"`
	}
	signal struct {
		Run    string `json:"run"`
		Exec   string `json:"exec"`
		Signal string `json:"signal"`
	}
	change struct {
		Run      string                    `json:"run"`
		Settings map[string]jsontext.Value `json:"settings"`
	}
	control struct {
		Run     string `json:"run"`
		Control string `json:"control"`
		Value   string `json:"value"`
	}
	answerAccess struct {
		Run     string `json:"run"`
		Request string `json:"request"`
		Answer  string `json:"answer"`
	}
	fetch struct {
		Run  string `json:"run"`
		Part string `json:"part"`
		File string `json:"file"`
		// Bytes and Digest are what the result named.
		Bytes  int64  `json:"bytes"`
		Digest string `json:"digest"`
	}
	export struct {
		Run   string `json:"run"`
		Force bool   `json:"force,omitzero"`
		File  string `json:"file"`
	}
	verify struct {
		Run  string `json:"run"`
		File string `json:"file,omitempty"`
	}
	remove struct {
		Run    string `json:"run"`
		Reason string `json:"reason"`
	}
)

// Messages to the daemon. Each request ends with one answer or one error.
type (
	hello struct {
		Protocol int `json:"protocol"`
	}
	none   struct{}
	newKey struct {
		Key       string `json:"key"`
		PublicKey string `json:"public_key"`
	}
	created struct {
		Run           jsontext.Value `json:"run"`
		RequestDigest string         `json:"request_digest"`
	}
	stored struct {
		Bytes  int64  `json:"bytes"`
		Digest string `json:"digest"`
	}
	verdict struct {
		Good          bool           `json:"good"`
		Deleted       bool           `json:"deleted"`
		Records       int            `json:"records"`
		SealedThrough *int64         `json:"sealed_through"`
		Faults        []string       `json:"faults"`
		Warnings      []string       `json:"warnings"`
		Losses        map[string]int `json:"losses"`
	}
	event struct {
		Number   int64  `json:"number"`
		Kind     string `json:"kind"`
		Record   int64  `json:"record,omitzero"`
		Verified int64  `json:"verified,omitzero"`
		Data     []byte `json:"data"`
	}
	followed struct {
		Record   int64 `json:"record"`
		Verified int64 `json:"verified"`
	}
	waiting struct {
		Code    string `json:"code"`
		Message string `json:"message"`
		AgainMS int64  `json:"again_in_ms"`
	}
	output struct {
		Stream   int    `json:"stream"`
		Position uint64 `json:"position"`
		Data     []byte `json:"data"`
	}
	gap struct {
		Stream int    `json:"stream"`
		From   uint64 `json:"from"`
		To     uint64 `json:"to"`
	}
	accepted struct {
		Bytes uint64 `json:"bytes"`
	}
	unsure struct {
		Bytes  int    `json:"bytes"`
		End    bool   `json:"end,omitzero"`
		Reason string `json:"reason"`
	}
	exited struct {
		Exit jsontext.Value `json:"exit"`
	}
	failure struct {
		Code    string         `json:"code"`
		Message string         `json:"message"`
		Status  int            `json:"status,omitzero"`
		Passing bool           `json:"passing"`
		Details jsontext.Value `json:"details,omitempty"`
	}
)

// No error here quotes what was read: it can be a secret.
var (
	errFrame = errors.New("a frame has 1 to 1,048,576 bytes, and all of them")
	errForm  = errors.New("the message does not have the form of the protocol")
)

func readFrame(r io.Reader) ([]byte, error) {
	var head [4]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		if errors.Is(err, io.EOF) {
			return nil, io.EOF
		}
		return nil, errFrame
	}
	n := binary.BigEndian.Uint32(head[:])
	if n == 0 || n > mostFrame {
		return nil, errFrame
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return nil, errFrame
	}
	return b, nil
}

// read takes each member once and by its exact name, and nothing that this version does not know.
func read(b []byte, into any) error {
	if json.Unmarshal(b, into, json.RejectUnknownMembers(true)) != nil {
		return errForm
	}
	return nil
}

func readEnvelope(b []byte) (envelope, error) {
	var e envelope
	if err := read(b, &e); err != nil || e.Version != version || e.Type == "" || e.Body.Kind() != '{' {
		return envelope{}, errForm
	}
	return e, nil
}

// writer sends whole messages, from many goroutines.
type writer struct {
	mu sync.Mutex
	w  io.Writer
}

var errLarge = errors.New("the answer is larger than one message")

func frameOf(kind string, id uint64, body any) ([]byte, error) {
	inner, err := json.Marshal(body, json.Deterministic(true))
	if err != nil {
		return nil, err
	}
	b, err := json.Marshal(envelope{version, kind, id, inner})
	clear(inner)
	if err != nil {
		return nil, err
	}
	if len(b) > mostFrame {
		return nil, errLarge
	}
	out := append(binary.BigEndian.AppendUint32(make([]byte, 0, 4+len(b)), uint32(len(b))), b...) //nolint:gosec // see above
	clear(b)
	return out, nil
}

func (w *writer) send(kind string, id uint64, body any) error {
	b, err := frameOf(kind, id, body)
	if err != nil {
		return err
	}
	defer clear(b)
	w.mu.Lock()
	defer w.mu.Unlock()
	_, err = w.w.Write(b)
	return err
}
