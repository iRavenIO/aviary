package remote

import (
	"context"
	"crypto/rand"
	stdjson "encoding/json"
	"encoding/json/jsontext"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"regexp"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/record"
)

// Server answers one daemon about one place.
type Server struct {
	out    *writer
	folder *os.Root
	path   string
	// pause is the wait before the second try of a stream. The next ones wait longer.
	pause time.Duration
	// write is how long a place may take to read a frame for a program. 0 leaves it to the client.
	write time.Duration

	mu    sync.Mutex
	known *open
	short *client.Client
	calls map[uint64]*call
	last  uint64
	tasks sync.WaitGroup
}

// call is one request that is not answered yet.
type call struct {
	s    *Server
	id   uint64
	kind string
	stop context.CancelCauseFunc
	// told and took get one value when the daemon said something more about this request. In attach, told is for what
	// writes to the place and took for what waits for the daemon.
	told, took chan struct{}

	mu       sync.Mutex
	streams  bool // follow and attach take more messages
	long     bool // it has a connection of its own
	attached bool
	event    int64
	position [3]uint64 // of the output that the daemon has taken
	pending  []byte    // typed, and not yet accepted by the program
	ended    bool      // no more is typed
	size     *resize   // not yet sent
	// Of the present connection of attach.
	allow [3]uint64
	base  uint64 // where the first pending byte of the input belongs
	sent  int    // how many pending bytes were sent
	given uint64 // input that the program took, from the beginning of the request

	questions questions // of a line
}

// Serve answers until the daemon closes the connection. folder is the only place for files.
func Serve(ctx context.Context, line io.ReadWriter, folder string) error {
	return serve(ctx, line, folder, 250*time.Millisecond, 0)
}

func serve(ctx context.Context, line io.ReadWriter, folder string, pause, write time.Duration) error {
	root, err := os.OpenRoot(folder)
	if err != nil {
		return errors.New("the folder of the helper cannot be opened")
	}
	defer func() { _ = root.Close() }()
	ctx, stop := context.WithCancel(ctx)
	s := &Server{out: &writer{w: line}, folder: root, path: folder, pause: pause, write: write, calls: map[uint64]*call{}}
	defer s.tasks.Wait()
	defer stop()
	if err := s.out.send("hello", 0, hello{version}); err != nil {
		return err
	}
	for {
		b, err := readFrame(line)
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		e, err := readEnvelope(b)
		if err != nil {
			clear(b)
			return err
		}
		err = s.take(ctx, e)
		clear(b) // it can have had a key or a secret, and nothing of it is used later
		clear(e.Body)
		if err != nil {
			return err
		}
	}
}

// messages are what the daemon says about a request that is open, and not requests of their own.
var messages = map[string]bool{"taken": true, "type": true, "type-end": true, "resize": true, "cancel": true, "reply": true}

func (s *Server) take(ctx context.Context, e envelope) error {
	if messages[e.Type] {
		return s.more(e)
	}
	err := s.begin(ctx, e)
	if err == nil || errors.Is(err, errOrder) {
		return err
	}
	return s.fail(e.ID, err)
}

var errOrder = fmt.Errorf("%w: the number of a request is not higher than the last one", errForm)

// begin starts the work on a request, or gives the error to answer.
func (s *Server) begin(ctx context.Context, e envelope) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if e.ID <= s.last {
		return errOrder // the numbers rise, so that an answer has one meaning
	}
	s.last = e.ID
	do, streams, err := s.request(e)
	long := ownLine[e.Type]
	if err == nil {
		err = s.room(e.Type, streams, long)
	}
	if err != nil {
		return err
	}
	ctx, stop := context.WithCancelCause(ctx)
	c := &call{s: s, id: e.ID, kind: e.Type, stop: stop, told: make(chan struct{}, 1), took: make(chan struct{}, 1), streams: streams, long: long, attached: e.Type == "attach"}
	s.calls[e.ID] = c
	s.tasks.Go(func() {
		defer stop(nil)
		answer, err := do(ctx, c)
		s.mu.Lock()
		delete(s.calls, e.ID)
		s.mu.Unlock()
		if err == nil {
			if err = s.out.send("answer", e.ID, answer); err == nil {
				return
			}
		}
		if ctx.Err() != nil {
			err = &client.Error{Code: "cancelled", Message: "The request was taken back."}
			if cause := context.Cause(ctx); errors.Is(cause, errTyped) {
				err = cause
			}
		}
		_ = s.fail(e.ID, err) // the reader sees a line that is gone
	})
	return nil
}

// ownLine are the requests with a client of their own.
var ownLine = map[string]bool{"follow": true, "attach": true, "input": true, "fetch": true, "export": true, "verify": true, "line": true}

// room says whether one more request can begin. The caller holds the lock.
func (s *Server) room(kind string, streams, long bool) error {
	open, lines, logs := 0, 0, 0
	log := map[string]bool{"export": true, "verify": true}
	for _, c := range s.calls {
		if log[c.kind] {
			logs++
		}
		if c.streams {
			open++
		}
		if c.long {
			lines++
		}
	}
	switch {
	case streams && open >= mostStreams:
		return &client.Error{Code: "too_many_streams", Message: fmt.Sprintf("%d runs and terminals of this place are open already. Close one of them first.", open)}
	case log[kind] && logs > 0:
		return &client.Error{Code: "too_many_requests", Message: "Another log is being taken or checked. One is done at a time."}
	case long && lines >= mostLong, len(s.calls) >= mostOpen:
		return &client.Error{Code: "too_many_requests", Message: "Too much is on its way to this place already. Try again when something of it is done."}
	}
	return nil
}

func (s *Server) fail(id uint64, err error) error {
	return s.out.send("error", id, failureOf(err))
}

func failureOf(err error) failure {
	f := failure{Code: "failed", Message: record.Show(err.Error()), Passing: client.Passing(err)}
	var said *client.Error
	var line *url.Error
	switch {
	case errors.Is(err, errLarge):
		f.Code = "answer_too_large"
	case errors.Is(err, errForm), errors.Is(err, errState):
		f.Code = "bad_request"
	case errors.Is(err, client.ErrLog):
		f.Code = "log_not_good"
	case errors.As(err, &said):
		f.Code, f.Message, f.Status = record.Show(said.Code), record.Show(said.Message), said.Status
		if len(said.Details) > 0 && len(said.Details) < 64<<10 && jsontext.Value(said.Details).IsValid() {
			f.Details = jsontext.Value(said.Details)
		}
	case errors.As(err, &line), errors.Is(err, io.ErrUnexpectedEOF):
		f.Code = "no_connection"
	}
	if len(f.Message) > 4096 {
		f.Message = f.Message[:4096]
		f.Message = record.Show(f.Message)
	}
	return f
}

var errState = errors.New("the first request is open, and it comes once")

type work = func(ctx context.Context, c *call) (any, error)

// request reads the body of a request at once, since its bytes are cleared, and gives what is to do. The caller holds the lock.
func (s *Server) request(e envelope) (do work, streams bool, err error) {
	switch e.Type {
	case "new-key":
		err = read(e.Body, &none{})
		return func(context.Context, *call) (any, error) {
			text, public, err := client.NewKey()
			defer clear(text)
			return newKey{string(text), public}, err
		}, false, err
	case "new-line":
		var b newLine
		err = read(e.Body, &b)
		return func(ctx context.Context, _ *call) (any, error) { return s.newLine(ctx, b) }, false, err
	case "choose":
		var b choose
		err = read(e.Body, &b)
		return func(context.Context, *call) (any, error) { return none{}, live.Choose(b.Folder.State, b.Take, b.Paths) }, false, err
	case "undo-folder":
		var b undo
		err = read(e.Body, &b)
		return func(ctx context.Context, _ *call) (any, error) {
			kept, err := b.Folder.Undo(ctx)
			return undone{append([]string{}, kept[:min(len(kept), mostNamed)]...)}, err
		}, false, err
	case "pack":
		return s.pack(e.Body)
	case "take-changes":
		return s.takeChanges(e.Body)
	case "open":
		b := &open{}
		if err = read(e.Body, b); err != nil {
			return nil, false, err
		}
		if s.known != nil {
			return nil, false, errState
		}
		s.known = b
		if s.short, err = s.client(); err != nil {
			s.known = nil
			return nil, false, err
		}
		return func(context.Context, *call) (any, error) { return none{}, nil }, false, nil
	}
	if s.known == nil {
		return nil, false, errState
	}
	short := s.short
	raw := func(from any, ask func(ctx context.Context) ([]byte, error)) (work, bool, error) {
		return func(ctx context.Context, _ *call) (any, error) {
			text, err := ask(ctx)
			return jsontext.Value(text), err
		}, false, read(e.Body, from)
	}
	switch e.Type {
	case "token":
		var b token
		if err = read(e.Body, &b); err == nil {
			s.known.Token = b.Token
		}
		return func(context.Context, *call) (any, error) { return none{}, nil }, false, err
	case "create":
		var b create
		var request client.Request
		if err = read(e.Body, &b); err == nil {
			err = read(b.Request, &request)
		}
		if err == nil && b.Key == "" {
			err = errForm // a second try of the daemon has to find the same run
		}
		return func(ctx context.Context, _ *call) (any, error) {
			run, err := short.Create(ctx, request, b.Key)
			return created{jsontext.Value(run.Raw), run.RequestDigest()}, err
		}, false, err
	case "input":
		return s.input(e.Body)
	case "secrets":
		return s.secrets(e.Body)
	case "get":
		var b aRun
		return raw(&b, func(ctx context.Context) ([]byte, error) { r, err := short.Get(ctx, b.Run); return r.Raw, err })
	case "stop":
		var b aRun
		return raw(&b, func(ctx context.Context) ([]byte, error) { r, err := short.Stop(ctx, b.Run); return r.Raw, err })
	case "renew":
		var b aRun
		err = read(e.Body, &b)
		return func(ctx context.Context, _ *call) (any, error) { return none{}, short.Renew(ctx, b.Run) }, false, err
	case "result":
		var b aRun
		return raw(&b, func(ctx context.Context) ([]byte, error) { r, err := short.Result(ctx, b.Run); return r.Raw, err })
	case "list":
		var b list
		return raw(&b, func(ctx context.Context) ([]byte, error) { return short.List(ctx, b.After, b.Limit, b.States) })
	case "remove":
		var b remove
		return raw(&b, func(ctx context.Context) ([]byte, error) { return short.Remove(ctx, b.Run, b.Reason) })
	case "signal":
		var b signal
		return raw(&b, func(ctx context.Context) ([]byte, error) { return short.Signal(ctx, b.Run, b.Exec, b.Signal) })
	case "change-settings":
		var b change
		return raw(&b, func(ctx context.Context) ([]byte, error) {
			settings := map[string]stdjson.RawMessage{}
			for key, v := range b.Settings {
				settings[key] = stdjson.RawMessage(v)
			}
			return short.ChangeSettings(ctx, b.Run, settings)
		})
	case "control":
		var b control
		return raw(&b, func(ctx context.Context) ([]byte, error) { return short.Control(ctx, b.Run, b.Control, b.Value) })
	case "access-requests":
		var b aRun
		return raw(&b, func(ctx context.Context) ([]byte, error) { return short.AccessRequests(ctx, b.Run) })
	case "answer-access":
		var b answerAccess
		return raw(&b, func(ctx context.Context) ([]byte, error) { return short.AnswerAccess(ctx, b.Run, b.Request, b.Answer) })
	case "fetch":
		return s.fetch(e.Body)
	case "export":
		return s.export(e.Body)
	case "verify":
		return s.verify(e.Body)
	case "line":
		var b holdLine
		var kept client.KeptLine
		if err = read(e.Body, &b); err == nil {
			err = read(b.Kept, &kept)
		}
		return func(ctx context.Context, c *call) (any, error) { return c.line(ctx, b, kept) }, false, err
	case "follow":
		var b follow
		if err = read(e.Body, &b); err == nil && b.After < 0 {
			err = errForm
		}
		return func(ctx context.Context, c *call) (any, error) { return c.follow(ctx, b) }, true, err
	case "attach":
		var b attach
		err = read(e.Body, &b)
		return func(ctx context.Context, c *call) (any, error) { return c.attach(ctx, b) }, true, err
	}
	return nil, false, errForm
}

// client opens the place anew. Each long request has one of its own, so that no other one waits for its connections. The
// caller holds the lock.
func (s *Server) client() (*client.Client, error) {
	k := s.known
	p := client.Place{Server: k.Place.Server, Relay: k.Place.Relay, Fingerprint: k.Place.Fingerprint, IdentityFile: "identity", CreatedBy: k.Place.CreatedBy, API: k.Place.API, Namespace: k.Place.Namespace}
	if k.Place.Fingerprint == "" || k.Place.Identity == "" {
		return nil, errors.New("a place needs its fingerprint and its identity")
	}
	for name, at := range map[string]*string{"ca": &p.CAFile, "key": &p.KeyFile, "token": &p.TokenFile} {
		if map[string]string{"ca": k.Place.CA, "key": k.Key, "token": k.Token}[name] != "" {
			*at = name
		}
	}
	return p.OpenFrom(func(name string) ([]byte, error) {
		switch name {
		case "identity":
			return []byte(k.Place.Identity), nil
		case "ca":
			return []byte(k.Place.CA), nil
		case "key":
			return []byte(k.Key), nil
		}
		s.mu.Lock() // a token is asked for with each call, and never while the lock is held
		defer s.mu.Unlock()
		return []byte(k.Token), nil
	})
}

func (s *Server) long() (*client.Client, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.client()
}

var fileForm = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)

var errFile = errors.New("a file is one name in the folder of the helper, of letters, digits, dots, - and _")

// at gives the path for a file that is written. A file that is there, also a link, is refused when it is made.
func (s *Server) at(name string) (string, error) {
	if !fileForm.MatchString(name) {
		return "", errFile
	}
	return s.path + "/" + name, nil
}

func (s *Server) input(body jsontext.Value) (work, bool, error) {
	var b input
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	if (len(b.Data) == 0) == (b.File == "") {
		return nil, false, errForm
	}
	return func(ctx context.Context, _ *call) (any, error) {
		defer clear(b.Data)
		c, err := s.long()
		if err != nil {
			return nil, err
		}
		defer c.Close()
		from := client.Input{Content: memory(b.Data), Bytes: int64(len(b.Data))}
		if b.File != "" {
			f, err := s.file(b.File)
			if err != nil {
				return nil, err
			}
			defer func() { _ = f.Close() }()
			about, err := f.Stat()
			if err != nil {
				return nil, errFile
			}
			from = client.Input{Content: f, Bytes: about.Size()}
		}
		return none{}, c.SendInput(ctx, b.Run, b.Name, from)
	}, false, nil
}

// file opens an ordinary file to read.
func (s *Server) file(name string) (*os.File, error) {
	if !fileForm.MatchString(name) {
		return nil, errFile
	}
	if about, err := s.folder.Lstat(name); err != nil || !about.Mode().IsRegular() || about.Size() == 0 {
		return nil, errFile
	}
	f, err := s.folder.Open(name)
	if err != nil {
		return nil, errFile
	}
	return f, nil
}

type memory []byte

func (m memory) ReadAt(p []byte, at int64) (int, error) {
	if at < 0 || at >= int64(len(m)) {
		return 0, io.EOF
	}
	n := copy(p, m[at:])
	if n < len(p) {
		return n, io.EOF
	}
	return n, nil
}

func (s *Server) secrets(body jsontext.Value) (work, bool, error) {
	var b secrets
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	about, values := []client.Secret{}, map[string][]byte{}
	for _, one := range b.Secrets {
		if _, twice := values[one.Name]; twice || len(one.Value) == 0 {
			return nil, false, errForm
		}
		about, values[one.Name] = append(about, client.Secret{Name: one.Name, Use: one.Use}), one.Value
	}
	if len(about) == 0 {
		return nil, false, errForm
	}
	short := s.short
	return func(ctx context.Context, _ *call) (any, error) {
		defer func() {
			for _, v := range values {
				clear(v)
			}
		}()
		return none{}, short.SendSecrets(ctx, client.Created(b.Run, b.RequestDigest), about, values)
	}, false, nil
}

func (s *Server) fetch(body jsontext.Value) (work, bool, error) {
	var b fetch
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	if _, ok := record.ParseHash(b.Digest); !ok || b.Bytes < 0 {
		return nil, false, errForm
	}
	to, err := s.at(b.File)
	return func(ctx context.Context, _ *call) (any, error) {
		c, err := s.long()
		if err != nil {
			return nil, err
		}
		defer c.Close()
		// What the daemon knows decides. The place cannot say something else now.
		return stored{b.Bytes, b.Digest}, c.FetchPart(ctx, b.Run, client.Part{Part: b.Part, Bytes: b.Bytes, Digest: b.Digest}, to)
	}, false, err
}

func (s *Server) export(body jsontext.Value) (work, bool, error) {
	var b export
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	to, err := s.at(b.File)
	return func(ctx context.Context, _ *call) (any, error) {
		c, err := s.long()
		if err != nil {
			return nil, err
		}
		defer c.Close()
		size, digest, err := c.ExportTo(ctx, b.Run, b.Force, to)
		return stored{size, digest}, err
	}, false, err
}

func (s *Server) verify(body jsontext.Value) (work, bool, error) {
	var b verify
	if err := read(body, &b); err != nil {
		return nil, false, err
	}
	return func(ctx context.Context, _ *call) (any, error) {
		c, err := s.long()
		if err != nil {
			return nil, err
		}
		defer c.Close()
		name := b.File
		if name == "" {
			name = "verify-" + rand.Text()
			defer func() { _ = s.folder.Remove(name) }()
			if _, _, err := c.ExportTo(ctx, b.Run, false, s.path+"/"+name); err != nil {
				return nil, err
			}
		}
		f, err := s.file(name)
		if err != nil {
			return nil, err
		}
		defer func() { _ = f.Close() }()
		about, err := f.Stat()
		if err != nil || about.Size() > mostLog {
			return nil, errFile
		}
		log, end, err := mapped(f, about.Size())
		if err != nil {
			return nil, errFile
		}
		defer end()
		v, good, err := c.Verify(log, b.Run)
		if err != nil {
			return nil, err
		}
		out := verdict{Good: good && !v.Deleted, Deleted: v.Deleted, Records: v.Records, SealedThrough: v.SealedThrough, Losses: v.Losses}
		for _, f := range v.Faults {
			out.Faults = append(out.Faults, string(f.Kind))
		}
		for _, w := range v.Warnings {
			out.Warnings = append(out.Warnings, string(w.Kind))
		}
		return out, nil
	}, false, nil
}

// more is a message about a request that is open. One about a request that has just ended means nothing any more.
func (s *Server) more(e envelope) error {
	s.mu.Lock()
	c, last := s.calls[e.ID], s.last
	s.mu.Unlock()
	if e.ID == 0 || e.ID > last {
		return errForm
	}
	var err error
	var set func()
	switch e.Type {
	case "cancel":
		if err = read(e.Body, &none{}); err == nil && c != nil {
			c.stop(nil)
		}
		return err
	case "reply":
		var b reply
		if err = read(e.Body, &b); err == nil && c != nil {
			if c.kind != "line" {
				return errForm
			}
			c.replied(b)
		}
		return err
	case "taken":
		var b taken
		if err = read(e.Body, &b); err == nil && (b.Stream < 0 || b.Stream > 2 || b.Event < 0) {
			err = errForm
		}
		set = func() {
			c.event = max(c.event, b.Event)
			c.position[b.Stream] = max(c.position[b.Stream], b.Position)
		}
	case "type":
		var b typed
		err = read(e.Body, &b)
		set = func() {
			if len(c.pending)+len(b.Data) > mostTyped {
				c.stop(errTyped) // also while there is no connection
				return
			}
			c.pending = append(c.pending, b.Data...)
			clear(b.Data)
		}
	case "type-end":
		err = read(e.Body, &none{})
		set = func() { c.ended = true }
	case "resize":
		var b resize
		if err = read(e.Body, &b); err == nil && (b.Columns < 1 || b.Columns > 1000 || b.Rows < 1 || b.Rows > 1000) {
			err = errForm
		}
		set = func() { c.size = &b }
	}
	if err != nil || c == nil {
		return err
	}
	if !c.streams || e.Type != "taken" && !c.attached {
		return errForm
	}
	c.mu.Lock()
	set()
	c.mu.Unlock()
	for _, to := range []chan struct{}{c.told, c.took} {
		select {
		case to <- struct{}{}:
		default: // it will look at all of it at once
		}
	}
	return nil
}

var errTyped error = &client.Error{Code: "typed_too_much", Message: "More was typed than the program has taken."}
