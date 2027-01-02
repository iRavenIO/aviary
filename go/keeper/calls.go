package keeper

import (
	"context"
	"crypto/sha512"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// The most of each at one time in one run. They are `limits.execs_at_once` and `limits.streams_per_run` of the place.
const (
	mostExecs   = 16
	mostStreams = 16
	mostEarly   = 256 // callers who join the program before it starts
	// mostCalls are the connections of the core at one time.
	mostCalls = 64

	maxCall = 1 << 20 // bytes of a body
	// callWait is how long the core may take for one request.
	callWait = time.Minute
	// lastStreams is how long the streams get at the end of the run for what is still on its way.
	lastStreams = 3 * time.Second
)

// calls serves the calls of the run API that need the living machine (api/run/v1, `x-aviary-served-by: keeper`, stop and
// extend). It hears the core alone, on connections that the core has proved (session.FromCore), and believes who it says
// the caller is: the core has checked the access of each call. A person has no way to here.
type calls struct {
	k      *Keeper
	server *http.Server
	ctx    context.Context
	end    context.CancelFunc

	streams sync.WaitGroup

	mu      sync.Mutex
	over    bool
	open    int // streams
	main    *live
	all     []*live // the execs, oldest first
	made    map[string]*made
	reading sync.Mutex // one body of an input at a time is in memory

	joins    sync.Mutex
	launched bool         // the log has the opening of the program
	early    []run.Record // who joined it before that
}

// made is what a createExec with one key has made.
type made struct {
	body  [sha512.Size384]byte
	ready chan struct{} // closed when live or err is set
	live  *live
	err   error
}

func newCalls(k *Keeper) *calls {
	c := &calls{k: k, made: map[string]*made{}}
	c.ctx, c.end = context.WithCancel(context.Background())
	r, terminal := k.cfg.Run, k.cfg.Request.Interaction == run.InteractionTerminal
	argv := k.cfg.Request.Program.Argv
	if k.cfg.Request.Program.Kind == run.KindAgent {
		argv = []string{k.cfg.Request.Program.Agent}
	}
	c.main = newLive(run.Exec{ID: link.MainExec, Kind: run.KindExec, Argv: argv, Cwd: k.cfg.Request.Program.Cwd, State: "running", OpenedBy: r.CreatedBy}, r.CreatedBy, terminal, terminal)
	c.main.touch = func() { k.driver.Touch() }
	c.main.starting, c.main.sent = c.launch, k.controls.sent
	c.server = &http.Server{
		Handler: c, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 2 * time.Minute, MaxHeaderBytes: 64 << 10,
		TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){},
	}
	return c
}

func (c *calls) serve(l net.Listener) {
	go func() { _ = c.server.Serve(session.Limit(l, mostCalls)) }()
}

// joinMain records who joined the run's own program. Before the program has started the record waits: the log of the run has
// not begun then, or does not have the program yet. A run that never starts it has nobody who joined.
func (c *calls) joinMain(ctx context.Context, r run.Record) error {
	c.joins.Lock()
	if !c.launched {
		defer c.joins.Unlock()
		// One record for each caller. Who is there now is counted with the streams.
		if slices.ContainsFunc(c.early, func(was run.Record) bool { return *was.Actor == *r.Actor }) {
			return nil
		}
		if len(c.early) >= mostEarly {
			return &run.Error{Code: run.LimitReached, Message: "Too many callers have joined this run before its program started.", Details: map[string]any{"limit": "streams_per_run"}}
		}
		c.early = append(c.early, r)
		return nil
	}
	c.joins.Unlock()
	if c.k.store.Record(ctx, r) != nil {
		return errNotRecorded
	}
	return nil
}

// began says whether the run's own program was started.
func (c *calls) began() bool {
	c.joins.Lock()
	defer c.joins.Unlock()
	return c.launched
}

// launch is called right before the run's own program starts, after its opening is in the log. What cannot be recorded does
// not happen: without the records of who joined, it does not start.
func (c *calls) launch(ctx context.Context) error {
	c.joins.Lock()
	defer c.joins.Unlock()
	for _, r := range c.early {
		r.Time = time.Now()
		if err := c.k.store.Record(ctx, r); err != nil {
			return err
		}
	}
	c.early, c.launched = nil, true
	return nil
}

// close lets the streams give their last bytes, and ends them.
func (c *calls) close() {
	c.main.finish(endRunEnded, run.Exit{})
	c.mu.Lock()
	c.over = true
	c.mu.Unlock()
	done := make(chan struct{})
	go func() { c.streams.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(lastStreams):
	}
	c.end()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if c.server.Shutdown(ctx) != nil {
		_ = c.server.Close()
	}
}

func (c *calls) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	name := r.Header.Get(session.RequestHeader)
	w.Header().Set("aviary-request-id", name)
	w.Header().Set("cache-control", "no-store")
	ways := http.NewResponseController(w)
	_ = ways.SetReadDeadline(time.Now().Add(callWait))
	_ = ways.SetWriteDeadline(time.Now().Add(2 * callWait))
	status, answer, err := c.call(w, r)
	if err != nil {
		status, answer = errorAnswer(err, name)
	}
	if answer == nil {
		return // it became a stream
	}
	text, err := json.Marshal(answer)
	if err != nil {
		status, text = http.StatusInternalServerError, nil
	}
	w.Header().Set("content-type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(append(text, '\n'))
}

// errorAnswer gives the one form of every error. What is not an error of the contract is not shown.
func errorAnswer(err error, name string) (int, any) {
	var e *run.Error
	if !errors.As(err, &e) {
		e = &run.Error{Code: run.Unavailable, Message: "The keeper of the run could not do this now."}
	}
	about := map[string]any{"code": e.Code, "message": e.Message, "request_id": name}
	if len(e.Details) > 0 {
		about["details"] = e.Details
	}
	return e.Code.Status(), map[string]any{"error": about}
}

func bad(message string) error { return &run.Error{Code: run.InvalidRequest, Message: message} }

func missing(what string) error {
	return &run.Error{Code: run.NotFound, Message: "The run has no such " + what + "."}
}

// notYet are the calls that this keeper does not serve, with the reason.
var notYet = map[string]string{
	"PUT files": "This keeper moves no single files yet.", "GET files": "This keeper moves no single files yet.",
}

func (c *calls) call(w http.ResponseWriter, r *http.Request) (int, any, error) {
	parts := strings.Split(strings.TrimPrefix(r.URL.EscapedPath(), "/"), "/")
	if len(parts) < 3 || parts[0] != "runs" {
		return 0, nil, missing("call")
	}
	if parts[1] != c.k.cfg.Run.ID {
		return 0, nil, &run.Error{Code: run.RunNotFound, Message: "This is the keeper of another run."}
	}
	by, err := run.ParseActor([]byte(r.Header.Get(session.ActorHeader)))
	if err != nil || r.Header.Get(session.RequestHeader) == "" {
		return 0, nil, &run.Error{Code: run.InvalidAccess, Message: "The core does not say who calls."}
	}
	what, rest := parts[2], parts[3:]
	if reason := notYet[r.Method+" "+what]; reason != "" {
		return 0, nil, &run.Error{Code: run.NotOffered, Message: "This is not offered here.", Details: map[string]any{"member": what, "reason": reason}}
	}
	d := c.k.driver
	// Stop and extend say by themselves what a run that is over means for them.
	switch key := r.Method + " " + what; {
	case key == "POST stop" && len(rest) == 0:
		return http.StatusOK, d.Stop(r.Context(), by), nil
	case key == "POST extend" && len(rest) == 0:
		var in struct {
			Minutes int `json:"max_minutes"`
		}
		if err := body(w, r, &in); err != nil {
			return 0, nil, err
		}
		now, err := d.Extend(r.Context(), by, in.Minutes)
		return http.StatusOK, now, err
	case (key == "GET inputs" || key == "PUT inputs") && len(rest) == 1:
		status, err := c.input(w, r, run.InputName(rest[0]))
		return http.StatusOK, status, err
	case key == "GET sealing-key" && len(rest) == 0:
		answer, err := c.k.sealingKey(r.Context())
		return http.StatusOK, answer, err
	case key == "GET line" && len(rest) == 0:
		return 0, nil, c.line(w, r, by)
	case key == "PUT secrets" && len(rest) == 1:
		var in run.SealedSecret
		if err := body(w, r, &in); err != nil {
			return 0, nil, err
		}
		status, err := d.PutSecret(r.Context(), rest[0], in)
		return http.StatusOK, status, err
	case key == "PATCH settings" && len(rest) == 0:
		var in struct {
			Settings map[string]any `json:"settings"`
		}
		if err := body(w, r, &in); err != nil {
			return 0, nil, err
		}
		if err := forPeople(by); err != nil {
			return 0, nil, err
		}
		now, err := c.k.rules.settings(r.Context(), by, in.Settings)
		return http.StatusOK, map[string]any{"settings": now}, err
	case key == "POST controls" && len(rest) == 0:
		var in run.Control
		if err := body(w, r, &in); err != nil {
			return 0, nil, err
		}
		if err := forPeople(by); err != nil {
			return 0, nil, err
		}
		now, err := c.k.controls.set(r.Context(), by, in)
		return http.StatusOK, now, err
	case key == "GET access-requests" && len(rest) == 0:
		return http.StatusOK, map[string]any{"access_requests": append(c.k.rules.open(), c.k.gateway.line.signing.asked()...)}, nil
	case key == "POST access-requests" && len(rest) == 2 && rest[1] == "answer":
		var in struct {
			Answer string `json:"answer"`
		}
		if err := body(w, r, &in); err != nil {
			return 0, nil, err
		}
		if err := forPeople(by); err != nil {
			return 0, nil, err
		}
		if c.k.gateway.line.signing.has(rest[0]) {
			return 0, nil, &run.Error{Code: run.NotOffered, Message: "Only the person at the other end of the line answers this.", Details: map[string]any{"member": "answer", "reason": "it is a signature with a key of that person"}}
		}
		err := c.k.rules.answer(r.Context(), by, rest[0], in.Answer)
		return http.StatusOK, map[string]any{"id": rest[0], "answer": in.Answer}, err
	case key == "GET terminal" && len(rest) == 0:
		// Without a terminal this is the output of the run's own program alone, and no input is taken (openapi, attachTerminal).
		// It is shown from before the start on: whoever follows from the creation has to be there before the program, since a
		// quick one is over before its `running` is seen, and the core keeps no output.
		if state, _ := d.Run(); state.State.Ended() {
			return 0, nil, wrongState(string(state.State), "The program of the run has no output now.")
		}
		return 0, nil, c.stream(w, r, by, c.find([]string{link.MainExec}))
	case what != "execs" || len(rest) > 2:
		return 0, nil, missing("call")
	}
	state, _ := d.Run()
	if state.State != run.Running && (r.Method != http.MethodGet || len(rest) == 2 || state.State != run.StateCutOff && state.State != run.Ending) {
		return 0, nil, wrongState(string(state.State), "The run is not in a state that allows this.")
	}
	switch {
	case r.Method == http.MethodPost && len(rest) == 0:
		return c.create(w, r, by)
	case r.Method == http.MethodGet && len(rest) == 0:
		answer, err := c.list(r)
		return http.StatusOK, answer, err
	}
	l := c.find(rest)
	switch {
	case l == nil:
		return 0, nil, missing("exec")
	case r.Method == http.MethodGet && len(rest) == 1:
		return http.StatusOK, l.exec(), nil
	case r.Method == http.MethodPost && rest[1] == "signal":
		var in struct {
			Signal string `json:"signal"`
		}
		if err := body(w, r, &in); err != nil {
			return 0, nil, err
		}
		if err := c.signal(r.Context(), by, l, in.Signal); err != nil {
			return 0, nil, err
		}
		return http.StatusOK, l.exec(), nil
	case r.Method == http.MethodGet && rest[1] == "stream":
		return 0, nil, c.stream(w, r, by, l)
	}
	return 0, nil, missing("call")
}

// forPeople refuses a caller that is no person and no key of one. The core names nobody else, so this is a second look.
func forPeople(by run.Actor) error {
	if by.Kind != "person" && by.Kind != "key" {
		return &run.Error{Code: run.InvalidAccess, Message: "Only a person changes the rules of a run."}
	}
	return nil
}

func wrongState(state, message string) error {
	return &run.Error{Code: run.WrongState, Message: message, Details: map[string]any{"state": state}}
}

// body reads a body of JSON whole and strictly.
func body(w http.ResponseWriter, r *http.Request, to any) error {
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxCall))
	d.DisallowUnknownFields()
	if d.Decode(to) != nil {
		return bad("The request breaks the contract: the body does not have its form.")
	}
	if _, err := d.Token(); !errors.Is(err, io.EOF) {
		return bad("The request breaks the contract: something stands after the body.")
	}
	return nil
}

// input takes the prompt and the environment. Files do not come this way: the core has them.
func (c *calls) input(w http.ResponseWriter, r *http.Request, name run.InputName) (run.InputStatus, error) {
	was, err := c.k.driver.Input(name)
	if err != nil || r.Method == http.MethodGet {
		return was, err
	}
	if name == run.InputFiles {
		return was, &run.Error{Code: run.NotOffered, Message: "This is not offered here.", Details: map[string]any{"member": "inputs/files", "reason": "The core takes the files of a run."}}
	}
	at, err := position(r, "position")
	if err != nil {
		return was, err
	}
	c.reading.Lock()
	defer c.reading.Unlock()
	b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxCall))
	if err != nil {
		return was, &run.Error{Code: run.TooLarge, Message: "The part is too large, or it broke off.", Details: map[string]any{"limit_bytes": maxCall}}
	}
	return c.k.driver.PutInput(r.Context(), name, max(at, 0), b)
}

// position reads a number of the query. It is -1 when the query does not have it.
func position(r *http.Request, name string) (int64, error) {
	q := r.URL.Query()
	if !q.Has(name) {
		return -1, nil
	}
	n, err := strconv.ParseInt(q.Get(name), 10, 64)
	if err != nil || n < 0 || len(q[name]) > 1 {
		return 0, bad("The request breaks the contract: " + name + " is no position.")
	}
	return n, nil
}

func (c *calls) find(rest []string) *live {
	if rest[0] == link.MainExec {
		c.opened()
		return c.main
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, l := range c.all {
		if l.id() == rest[0] {
			return l
		}
	}
	return nil
}

// opened fills in when the run's own program began.
func (c *calls) opened() {
	r, _ := c.k.driver.Run()
	c.main.mu.Lock()
	defer c.main.mu.Unlock()
	if r.StartedAt.Time.IsZero() {
		return
	}
	c.main.about.OpenedAt = r.StartedAt
}

func (c *calls) list(r *http.Request) (any, error) {
	q := r.URL.Query()
	limit := 200
	if q.Has("limit") {
		n, err := strconv.Atoi(q.Get("limit"))
		if err != nil || n < 1 || n > 200 {
			return nil, bad("The request breaks the contract: limit is 1 to 200.")
		}
		limit = n
	}
	c.opened()
	c.mu.Lock()
	all := append([]*live{c.main}, c.all...)
	c.mu.Unlock()
	slices.Reverse(all)
	if after := q.Get("cursor"); after != "" {
		at := slices.IndexFunc(all, func(l *live) bool { return l.id() == after })
		if at < 0 {
			return nil, bad("The request breaks the contract: the cursor is not of this list.")
		}
		all = all[at+1:]
	}
	next := any(nil)
	if len(all) > limit {
		all = all[:limit]
		next = all[limit-1].id()
	}
	out := make([]run.Exec, 0, len(all))
	for _, l := range all {
		out = append(out, l.exec())
	}
	return map[string]any{"execs": out, "next_cursor": next}, nil
}

// create starts a program. A repeat with the same key gets the first one.
func (c *calls) create(w http.ResponseWriter, r *http.Request, by run.Actor) (int, any, error) {
	key := r.Header.Get("idempotency-key")
	if !keyForm(key) {
		return 0, nil, bad("The request breaks the contract: the header idempotency-key is missing or has another form.")
	}
	text, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxCall))
	if err != nil {
		return 0, nil, &run.Error{Code: run.TooLarge, Message: "The request is too large.", Details: map[string]any{"limit_bytes": maxCall}}
	}
	in, err := run.ParseExec(text)
	if err != nil {
		return 0, nil, err
	}
	if in.User != "" {
		return 0, nil, &run.Error{Code: run.NotOffered, Message: "This is not offered here.", Details: map[string]any{"member": "user", "reason": "This keeper starts programs as the user of the run alone."}}
	}
	// A key belongs to who chose it: nobody else gets the program of another one by it.
	mine := by.Kind + "\x00" + by.ID + "\x00" + by.VouchedBy + "\x00" + by.VoucherID + "\x00" + key
	c.mu.Lock()
	m, there := c.made[mine]
	if !there {
		n := 0
		for _, m := range c.made {
			if m.live == nil || !m.live.over() {
				n++
			}
		}
		if c.over || n >= mostExecs {
			c.mu.Unlock()
			return 0, nil, &run.Error{Code: run.LimitReached, Message: "The run has all the programs that it may have at one time.", Details: map[string]any{"limit": "execs_at_once"}}
		}
		m = &made{body: sha512.Sum384(text), ready: make(chan struct{})}
		c.made[mine] = m
	}
	c.mu.Unlock()
	if !there {
		go c.start(by, in, mine, m)
	} else if m.body != sha512.Sum384(text) {
		return 0, nil, &run.Error{Code: run.IdempotencyConflict, Message: "The key was used for another request."}
	}
	select {
	case <-m.ready:
	case <-r.Context().Done():
		return 0, nil, r.Context().Err()
	}
	if m.err != nil {
		return 0, nil, m.err
	}
	if there {
		w.Header().Set("idempotent-replay", "true")
	}
	return http.StatusCreated, m.live.exec(), nil
}

func keyForm(key string) bool {
	return len(key) >= 16 && len(key) <= 128 && !strings.ContainsFunc(key, func(r rune) bool {
		return (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && r != '-' && r != '_'
	})
}

// start runs a program to its end. It is ready when the program runs, or has ended without that.
func (c *calls) start(by run.Actor, in run.ExecRequest, key string, m *made) {
	ready := sync.OnceFunc(func() { close(m.ready) })
	defer ready()
	e := Exec{Argv: in.Argv, Dir: in.Cwd, Environment: in.Environment, Limit: time.Duration(in.TimeLimitSeconds) * time.Second}
	if in.Kind == run.KindShell {
		e.Argv, e.Shell = []string{"/bin/sh", "-l"}, true
	}
	if t := in.Terminal; t != nil {
		e.Terminal = &link.Size{Columns: uint16(t.Columns), Rows: uint16(t.Rows)} //nolint:gosec // 1 to 1000
	}
	l := newLive(run.Exec{Kind: in.Kind, Argv: in.Argv, Cwd: in.Cwd, State: "running", OpenedBy: by}, by, in.Stdin || in.Terminal != nil, in.Terminal != nil)
	if l.takes {
		e.Input = l.from
	}
	e.Output, e.Error = liveOutput{l, 1}, liveOutput{l, 2}
	e.Opened = func(id string) {
		l.change(func() { l.about.ID, l.about.OpenedAt = id, run.Time{Time: time.Now().UTC().Truncate(time.Millisecond)} })
		c.mu.Lock()
		m.live, c.all = l, append(c.all, l)
		c.mu.Unlock()
	}
	e.Started = ready
	e.Ended = func(why string, exit run.Exit) {
		_ = l.from.CloseWithError(errNoInput)
		l.finish(why, exit)
	}
	_, err := c.k.Exec(c.ctx, by, e)
	if m.live == nil { // it was not even opened
		c.mu.Lock()
		m.err = err
		delete(c.made, key)
		c.mu.Unlock()
		return
	}
	ready()
	time.AfterFunc(keptEnded, l.forget)
	c.mu.Lock()
	defer c.mu.Unlock()
	// The oldest that have ended are in the log and nowhere else.
	ended := 0
	for _, l := range slices.Backward(c.all) {
		if !l.over() {
			continue
		}
		if ended++; ended > lastEnded {
			c.all = slices.DeleteFunc(c.all, func(o *live) bool { return o == l })
			for k, m := range c.made {
				if m.live == l {
					delete(c.made, k)
				}
			}
			l.drop()
			break
		}
	}
}

// signal sends a signal to a program that runs, once it is recorded who did it.
func (c *calls) signal(ctx context.Context, by run.Actor, l *live, name string) error {
	if !slices.Contains(link.Signals, name) {
		return bad("The request breaks the contract: there is no such signal.")
	}
	id, m := l.id(), c.k.machine
	over := func() bool {
		if p := m.execs.find(id); p != nil {
			return isDone(p.exited) || isDone(p.over)
		}
		return isDone(m.exited)
	}
	if over() {
		return wrongState("closed", "The program has ended.")
	}
	err := c.k.store.Record(ctx, run.Record{
		Time: time.Now(), Kind: "system", Outcome: outcomeOK, Summary: "Signal sent", Actor: &by,
		Attrs: map[string]any{"note": "control", "control": "signal", "value": name, "id": id},
	})
	if err != nil {
		return errNotRecorded
	}
	if r, _ := c.k.driver.Run(); r.State != run.Running {
		return wrongState(string(r.State), "The run has ended meanwhile.")
	}
	return m.send(link.Signal{ID: id, Signal: name}) // one that has ended meanwhile is no error for the guest
}

func isDone(c <-chan struct{}) bool {
	select {
	case <-c:
		return true
	default:
		return false
	}
}
