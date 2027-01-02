package remote

import (
	"bytes"
	"context"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"maps"
	"slices"
	"sync"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/line"
)

// The line of a run to this Mac. The helper checks what the run asks, holds the calls of the model against the rules, and keeps the
// folder the same. The SSH agent, the person's list of servers, the sign-in and the person are with the daemon, which is asked.
type (
	newLine struct {
		// SignWith is the public half of a key, as in a file .pub.
		SignWith string             `json:"sign_with,omitempty"`
		Model    *client.KeptModel  `json:"model,omitempty"`
		Folder   *client.KeptFolder `json:"folder,omitempty"`
	}
	madeLine struct {
		Line client.Line    `json:"line"` // for the request
		Kept jsontext.Value `json:"kept"` // for the Keychain. It has the private key of the line
	}
	holdLine struct {
		Kept          jsontext.Value `json:"kept"`
		Run           string         `json:"run"`
		RequestDigest string         `json:"request_digest"`
		// Resources is the folder of the app with the definitions of the agents, for a line with model.
		Resources string `json:"resources,omitempty"`
	}
	choose struct {
		Folder client.KeptFolder `json:"folder"`
		Take   string            `json:"take"`
		Paths  []string          `json:"paths,omitempty"`
	}
	undo struct {
		Folder client.KeptFolder `json:"folder"`
	}
	undone struct {
		Kept []string `json:"kept"` // what the person changed after the run, and is still there
	}

	lineUp struct {
		Up bool `json:"up"`
	}
	askHost struct {
		Question uint64 `json:"question"`
		Host     string `json:"host"`
		Key      []byte `json:"key"`
	}
	askSign struct {
		Question      uint64 `json:"question"`
		Key           string `json:"key"`
		Git           bool   `json:"git"`
		User          string `json:"user,omitempty"`
		Host          string `json:"host,omitempty"`
		HostKey       string `json:"host_key,omitempty"`
		HostChecked   bool   `json:"host_checked"`
		HostElsewhere bool   `json:"host_elsewhere"`
		OnceOnly      bool   `json:"once_only"`
	}
	askAgent struct {
		Question uint64 `json:"question"`
		Message  []byte `json:"message"`
	}
	askSignIn struct {
		Question uint64 `json:"question"`
	}
	closeQuestion struct {
		Question uint64 `json:"question"`
	}
	// folderStatus is the state of a live copy. Of each list the first mostNamed are named.
	folderStatus struct {
		live.Status
		Waiting int `json:"waiting"` // how many paths wait for a choice
		Stays   int `json:"stays"`   // how many stay on their side
	}
	modelCall struct {
		Method string `json:"method"`
		Path   string `json:"path"`
		Status int    `json:"status,omitzero"`
		Why    string `json:"why,omitempty"`
	}
	// reply is the answer of the daemon to one question. Each question reads its own member.
	reply struct {
		Question uint64 `json:"question"`
		Known    string `json:"known,omitempty"`
		Answer   string `json:"answer,omitempty"`
		Data     []byte `json:"data,omitempty"`
		Token    string `json:"token,omitempty"`
		Account  string `json:"account,omitempty"`
		// Over says that the sign-in of this Mac ran out. The call waits for a new one.
		Over bool `json:"over,omitzero"`
		// Failed says that the daemon has no answer.
		Failed bool `json:"failed,omitzero"`
	}
)

// mostNamed is how many paths of one list go to the daemon. The state folder has all of them.
const mostNamed = 200

func statusOf(s live.Status) folderStatus {
	out := folderStatus{Status: s, Waiting: len(s.Conflicts) + len(s.RunDeletes) + len(s.MacDeletes), Stays: len(s.Left)}
	for _, list := range []*[]string{&out.Conflicts, &out.RunDeletes, &out.MacDeletes} {
		*list = (*list)[:min(len(*list), mostNamed)]
	}
	if len(s.Left) > mostNamed {
		out.Left = map[string]string{}
		for _, path := range slices.Sorted(maps.Keys(s.Left))[:mostNamed] {
			out.Left[path] = s.Left[path]
		}
	}
	return out
}

// questions are those of one line that the daemon has not answered yet.
type questions struct {
	mu   sync.Mutex
	last uint64
	open map[uint64]chan reply
}

var errNoAnswer = errors.New("this machine gave no answer")

// ask sends one question and waits. A question that nobody needs any more is taken back.
func (c *call) ask(ctx context.Context, kind string, body func(question uint64) any) (reply, error) {
	q := &c.questions
	back := make(chan reply, 1)
	q.mu.Lock()
	q.last++
	n := q.last
	if q.open == nil {
		q.open = map[uint64]chan reply{}
	}
	q.open[n] = back
	q.mu.Unlock()
	defer func() {
		q.mu.Lock()
		delete(q.open, n)
		q.mu.Unlock()
	}()
	if err := c.s.out.send(kind, c.id, body(n)); err != nil {
		return reply{}, err
	}
	select {
	case r := <-back:
		if r.Failed {
			return reply{}, errNoAnswer
		}
		return r, nil
	case <-ctx.Done():
		_ = c.s.out.send("question-over", c.id, closeQuestion{n})
		return reply{}, ctx.Err()
	}
}

// replied gives an answer to who waits for it. One that nobody waits for is late, and no fault.
func (c *call) replied(r reply) {
	c.questions.mu.Lock()
	defer c.questions.mu.Unlock()
	if back := c.questions.open[r.Question]; back != nil {
		delete(c.questions.open, r.Question)
		back <- r
	}
}

func (s *Server) newLine(ctx context.Context, b newLine) (any, error) {
	var channels []line.Channel
	var key []byte
	if b.SignWith != "" {
		var good bool
		if key, good = client.PublicKey(b.SignWith); !good {
			return nil, errors.New("this is no public SSH key")
		}
		channels = append(channels, line.Sign)
	}
	if b.Model != nil {
		channels = append(channels, line.Model)
	}
	if b.Folder != nil {
		folder, err := client.NewKeptFolder(ctx, b.Folder.Dir, b.Folder.State, b.Folder.Exclude)
		if err != nil {
			return nil, err
		}
		b.Folder, channels = folder, append(channels, line.Files)
	}
	own, asked, err := client.NewLine(channels...)
	if err != nil {
		return nil, err
	}
	if key != nil {
		asked.SSHKey = publicWords(b.SignWith)
	}
	kept, err := client.KeepLine(client.Run{}, own, *asked)
	if err != nil {
		return nil, err
	}
	kept.SignWith, kept.Model, kept.Folder = key, b.Model, b.Folder
	text, err := json.Marshal(kept)
	return madeLine{*asked, text}, err
}

// publicWords are the kind and the key of a file .pub, without the comment, which can name a person.
func publicWords(text string) string {
	words := bytes.Fields([]byte(text))
	return string(bytes.Join(words[:2], []byte(" ")))
}

var hostKnown = map[string]client.HostKnown{
	"unknown": client.HostUnknown, "same": client.HostSame, "other": client.HostOther, "elsewhere": client.HostElsewhere,
}

// line answers the questions of a run until the request is taken back.
func (c *call) line(ctx context.Context, b holdLine, kept client.KeptLine) (any, error) {
	own, err := c.s.long()
	if err != nil {
		return nil, err
	}
	defer own.Close()
	kept.Run, kept.Asked = b.Run, b.RequestDigest
	answers := client.LineAnswers{}
	if kept.SignWith != nil {
		signer := &client.Signer{Key: kept.SignWith, Known: c.known, Agent: c.agent, Ask: c.person}
		answers[line.Sign] = signer.Answer
	}
	if kept.Model != nil {
		way, err := client.ReadSignInWay(b.Resources, kept.Model.Agent, kept.Model.Slot, kept.Model.Choice)
		if err != nil {
			return nil, err
		}
		caller := &client.ModelCaller{Way: way, SignIn: c.signIn, Told: func(m client.ModelCall) {
			_ = c.s.out.send("model-call", c.id, modelCall{m.Method, m.Path, m.Status, m.Why})
		}}
		answers[line.Model] = caller.Answer
	}
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	if kept.Folder != nil {
		folder, err := kept.Folder.Open(ctx, func(s live.Status) { _ = c.s.out.send("folder", c.id, statusOf(s)) })
		if err != nil {
			return nil, err
		}
		defer func() { stop(); _ = folder.Close() }()
		answers[line.Files] = folder.Answer
	}
	return none{}, own.TakeUp(ctx, kept, answers, func(up bool) { _ = c.s.out.send("line", c.id, lineUp{up}) })
}

func (c *call) known(ctx context.Context, host string, key []byte) client.HostKnown {
	r, err := c.ask(ctx, "ask-host", func(n uint64) any { return askHost{n, host, key} })
	known, good := hostKnown[r.Known]
	if err != nil || !good {
		return client.HostOther // without an answer nothing is signed
	}
	return known
}

func (c *call) agent(ctx context.Context, message []byte) ([]byte, error) {
	r, err := c.ask(ctx, "ask-agent", func(n uint64) any { return askAgent{n, message} })
	return r.Data, err
}

func (c *call) person(ctx context.Context, q client.SignQuestion) string {
	r, _ := c.ask(ctx, "ask-sign", func(n uint64) any {
		return askSign{n, q.Key, q.Git, q.User, q.Host, q.HostKey, q.HostChecked, q.HostElsewhere, q.OnceOnly}
	})
	return r.Answer
}

func (c *call) signIn(ctx context.Context) (client.SignIn, error) {
	r, err := c.ask(ctx, "ask-sign-in", func(n uint64) any { return askSignIn{n} })
	switch {
	case err != nil:
		return client.SignIn{}, err
	case r.Over || r.Token == "":
		return client.SignIn{}, client.ErrSignInOver
	}
	return client.SignIn{Token: r.Token, Account: r.Account}, nil
}
