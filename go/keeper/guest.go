package keeper

import (
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/iRavenIO/aviary/go/keeper/tunnel"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// DefaultDir is where a program starts that names no folder: the workspace of the run.
const DefaultDir = "/workspace"

// drainWait is how long the output of a program may still come after its end. A process that it left
// behind can keep the output open until the machine is stopped.
const drainWait = 2 * time.Second

// ErrGuest says that the guest broke the protocol, or that the machine does not fit. The link ends then.
var ErrGuest = errors.New("keeper: the machine cannot be used")

// machine is run.Guest over a link. The other end holds the program, and the program can become root, so
// nothing from it is believed beyond what it can harm by itself.
type machine struct {
	link *link.Link
	cfg  machineConfig

	fault  sync.Once
	reason error
	lost   chan struct{}

	sendMu  sync.Mutex
	control *link.Stream

	mu         sync.Mutex
	greeted    time.Time
	hello      chan link.Hello
	configured chan link.Configured
	started    chan error // of the run's own program
	exited     chan struct{}
	stopped    chan struct{}
	exit       link.Exited
	state      struct {
		hello, configure, configured, start, answered, exited, stop, stopped bool
	}
	streams  map[string]bool // channels that were opened, each once
	reports  bool
	env      map[string]string
	prompt   string // of an agent
	out, err *output
	execs    execs
	files    *machineFiles
	checking struct { // the checkpoints
		stop func()
		over chan struct{}
	}
	sender *run.Actor // who sent the upload of the run, when the core knows it

	size   link.Size // of the terminal of the run's own program
	kernel string    // as the guest said it, checked
	root   atomic.Bool
}

type machineConfig struct {
	mac   string
	walls *Walls
	// resume is how long the program goes on without the link.
	resume time.Duration
	// authority gives the certificate of the run's own authority, which the proxy makes.
	authority func(context.Context) (string, error)
	// tunnel gives the carrier of the machine's packets, nil as long as there is none.
	tunnel func() *tunnel.Tunnel
	// placeholders are the variables that stand for a secret, known once the gateway has started. nil: none.
	placeholders func() map[string]string
	// endedBy says who ends the run, nil for nobody.
	endedBy func() *run.Actor
	// files does what the run asks for with files.
	files *machineFiles
	// cloned takes the rule of the clone away.
	cloned  func(context.Context) error
	refusal <-chan error // says why the clone cannot be, while it runs
	record  func(context.Context, run.Record) error
	// drops is told how many packets tried to leave the machine past the tunnel.
	drops func(uint64)
	// mode is told each permission mode that the agent's own hook reports.
	mode func(string)
	// sign answers a question for a signature, one call for each. nil: the programs have no socket for it.
	sign func(context.Context, *link.Stream)
	// isolation is set at the level vm: the guest's kernel must be one of its own.
	isolation *Isolation
	// output takes what the program writes. It must not wait.
	stdout, stderr io.Writer
	outputLost     func(error)
	// checkpoints are made while the program runs. nil: none.
	checkpoints func(context.Context)
	// main is told what the run's own program writes and how it ended. nil: nobody looks.
	main *live
	// agent is the run's coding agent. nil: a plain command.
	agent *agent
}

func newMachine(l *link.Link, cfg machineConfig) *machine {
	m := &machine{
		link: l, cfg: cfg, lost: make(chan struct{}), size: link.Size{Columns: 80, Rows: 24},
		hello: make(chan link.Hello, 1), configured: make(chan link.Configured, 1), started: make(chan error, 1),
		exited: make(chan struct{}), stopped: make(chan struct{}), streams: map[string]bool{},
		out: newOutput(cfg.stdout, cfg.outputLost), err: newOutput(cfg.stderr, cfg.outputLost), execs: execs{all: map[string]*process{}}, files: cfg.files,
	}
	if cfg.main != nil {
		m.out.live, m.err.live = liveOutput{cfg.main, 1}, liveOutput{cfg.main, 2}
	}
	go func() {
		<-l.Done()
		m.fail(l.Err())
	}()
	go m.accept(link.Main)
	go m.accept(link.Frames)
	return m
}

// fail ends the link. The guest then ends the program and its network by itself.
func (m *machine) fail(why error) {
	m.fault.Do(func() {
		m.reason = why
		close(m.lost)
		go func() { _ = m.link.Close() }()
	})
}

// why says what ended the link, or nil when it did not end or ended in order.
func (m *machine) why() error {
	select {
	case <-m.lost:
		return m.reason
	default:
		return nil
	}
}

// unfit says that the machine keeps to the protocol and cannot be used. The driver ends the run then.
func unfit(format string, a ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrGuest}, a...)...)
}

// broke ends the link of a guest that broke the protocol.
func (m *machine) broke(format string, a ...any) error {
	err := unfit(format, a...)
	m.fail(err)
	return err
}

// Lost implements run.Guest.
func (m *machine) Lost() <-chan struct{} { return m.lost }

func wait[T any](ctx context.Context, m *machine, c <-chan T) (T, error) {
	var none T
	select {
	case v := <-c:
		return v, nil
	default:
	}
	select {
	case v := <-c:
		return v, nil
	case <-m.lost:
		return none, fmt.Errorf("%w: it is gone: %w", ErrGuest, m.reason)
	case <-ctx.Done():
		return none, ctx.Err()
	}
}

func (m *machine) send(msg link.Message) error {
	m.sendMu.Lock()
	defer m.sendMu.Unlock()
	return link.WriteMessage(m.control, msg)
}

// greet waits for the machine and its first message.
func (m *machine) greet(ctx context.Context) (link.Hello, error) {
	c, err := m.link.OpenChannel(ctx, link.ControlChannel, "")
	if err != nil {
		return link.Hello{}, err
	}
	m.sendMu.Lock()
	m.control = c
	m.sendMu.Unlock()
	go m.listen()
	hello, err := wait(ctx, m, m.hello)
	m.mu.Lock()
	m.greeted = time.Now()
	m.mu.Unlock()
	if err == nil && hello.Contract != link.ContractVersion {
		err = unfit("its guest program speaks version %d of the contract, not %d", hello.Contract, link.ContractVersion)
	}
	return hello, err
}

// greetedAt is when the machine first answered.
func (m *machine) greetedAt() time.Time {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.greeted
}

// Left returns when a machine that lost its keeper is there and no process of its program is left. Its files can be
// fetched then, and nothing can start in it any more.
func (m *machine) Left(ctx context.Context) error {
	hello, err := m.greet(ctx)
	if err != nil {
		return err
	}
	if !hello.Ended {
		return unfit("it is a new one and has nothing of the run")
	}
	return m.Stop(ctx, 0)
}

// Ready implements run.Guest: it waits for the guest, has it set up its network, and proves wall 3.
func (m *machine) Ready(ctx context.Context) error {
	hello, err := m.greet(ctx)
	switch {
	case err != nil:
		return err
	case hello.Ended:
		return unfit("it had another keeper before, and its program is over")
	}
	// Before anything is given to the machine, also the certificate: a VM was asked for, and only one gets it.
	if i := m.cfg.isolation; i != nil {
		if why := i.shares(hello); why != "" {
			return unfit("the level vm was asked for, and %s", why)
		}
		m.mu.Lock()
		m.kernel = hello.Kernel
		m.mu.Unlock()
	}
	authority, err := m.cfg.authority(ctx)
	if err != nil {
		return err
	}
	if err := m.cfg.walls.alive(ctx); err != nil {
		return err
	}
	if err := m.cfg.walls.canaryAnswers(ctx); err != nil {
		return err
	}
	m.mu.Lock()
	m.state.configure = true
	m.mu.Unlock()
	if err := m.send(link.Configure{MAC: m.cfg.mac, CertificateAuthority: authority, Probes: m.cfg.walls.Addresses(), Canary: m.cfg.walls.Canary(), ResumeSeconds: int(m.cfg.resume / time.Second), Sign: m.cfg.sign != nil}); err != nil {
		return err
	}
	done, err := wait(ctx, m, m.configured)
	if err != nil {
		return err
	}
	if done.RuleLate {
		// A visit that shows no mark counts only when its time is over. Nobody hides one behind this word.
		select {
		case <-time.After(wallWait + time.Second/2):
		case <-m.cfg.walls.Broken():
		case <-ctx.Done():
		}
		if m.cfg.walls.fell() {
			return m.cfg.walls.fall.err()
		}
		return fmt.Errorf("%w: the keeper's canary stayed open for %s", errRuleLate, link.CanaryWait)
	}
	if done.Error != "" {
		return unfit("it is not ready: %q", done.Error)
	}
	// The guest's word is not enough. The listeners must have been there all the time, and seen nobody. The probe
	// also tells which address is the machine's own node.
	if err := m.cfg.walls.proven(ctx); err != nil {
		return err
	}
	return m.cfg.walls.reached(done.Reached)
}

// notes says after the start marker which machine a run at the level vm got.
func (m *machine) notes() []run.Record {
	i := m.cfg.isolation
	if i == nil {
		return nil
	}
	m.mu.Lock()
	kernel := m.kernel
	m.mu.Unlock()
	node := i.nodeAt(m.cfg.walls.machineNode()).Kernel
	attrs := map[string]any{"note": "machine", "level": levelVM, "runtimeClass": i.RuntimeClass, "kernel": kernel}
	said := "an unknown kernel"
	if node != "" {
		attrs["nodeKernel"], said = node, node
	}
	return []run.Record{{
		ID: "machine", Kind: "system", Summary: fmt.Sprintf("The machine of the run is a VM of the RuntimeClass %s: its kernel is %s, that of its node %s.", i.RuntimeClass, kernel, said),
		Attrs: attrs,
	}}
}

func (m *machine) grantRoot() { m.root.Store(true) }

// NodeWall implements run.Guest.
func (m *machine) NodeWall() run.NodeWall { return m.cfg.walls.ownNode() }

// listen reads the messages of the guest until the link ends.
func (m *machine) listen() {
	for {
		msg, err := link.ReadMessage(m.control, link.ControlChannel, link.GuestSide)
		if err != nil {
			m.fail(fmt.Errorf("the control stream: %w", err))
			return
		}
		if err := m.take(msg); err != nil {
			return
		}
	}
}

func (m *machine) take(msg link.Message) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	s := &m.state
	if !s.hello {
		h, ok := msg.(link.Hello)
		if !ok {
			return m.broke("its first message is no hello")
		}
		s.hello = true
		m.hello <- h
		return nil
	}
	switch v := msg.(type) {
	case link.Configured:
		if !s.configure || s.configured {
			return m.broke("a configured that nobody asked for")
		}
		s.configured = true
		m.configured <- v
	case link.Started:
		if p := m.other(v.ID); p != nil {
			if p.answered {
				return m.broke("a second answer to a start")
			}
			p.answered = true
			p.answer <- nil
			return nil
		}
		if v.ID != link.MainExec || !s.start || s.answered {
			return m.broke("a started that nobody asked for")
		}
		s.answered = true
		m.started <- nil
	case link.NotStarted:
		if p := m.other(v.ID); p != nil {
			if p.answered {
				return m.broke("a second answer to a start")
			}
			p.answered = true
			p.answer <- fmt.Errorf("%w: %q", errNotStarted, v.Error)
			return nil
		}
		if v.ID != link.MainExec || !s.start || s.answered {
			return m.broke("a not started that nobody asked for")
		}
		s.answered = true
		m.started <- fmt.Errorf("the machine did not start the program: %q", v.Error)
	case link.Exited:
		if p := m.other(v.ID); p != nil {
			select {
			case <-p.exited:
				return m.broke("a second end of a program")
			default:
			}
			if !p.answered {
				return m.broke("an exited for no program that runs")
			}
			p.exit = v
			close(p.exited)
			return nil
		}
		if v.ID != link.MainExec || !s.answered || s.exited {
			return m.broke("an exited for no program that runs")
		}
		s.exited = true
		m.exit = v
		close(m.exited)
	case link.Stopped:
		if !s.stop || s.stopped {
			return m.broke("a stopped that nobody asked for")
		}
		s.stopped = true
		close(m.stopped)
	default:
		return m.broke("a message that has no place here")
	}
	return nil
}

// accept takes the streams that the guest opens on one lane.
func (m *machine) accept(lane link.Lane) {
	for {
		s, err := m.link.Accept(context.Background(), lane)
		if err != nil {
			m.fail(err)
			return
		}
		ch, id, err := s.Channel()
		if err != nil {
			m.fail(err)
			return
		}
		if err := m.serve(s, ch, id); err != nil {
			return
		}
	}
}

// other returns the program beside the run's own with this id, or nil. An id of a transfer of files is none.
func (m *machine) other(id string) *process {
	if p := m.execs.find(id); p != nil && p.answer != nil {
		return p
	}
	return nil
}

// receive takes a stream that only the guest writes to.
func receive(s *link.Stream, o *output) {
	_ = s.CloseWrite()
	go func() {
		defer func() { _ = s.Close() }()
		o.copy(s)
	}()
}

var errNotStarted = errors.New("keeper: the machine did not start the program")

func (m *machine) serve(s *link.Stream, ch link.Channel, id string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if p := m.other(id); p != nil {
		if ch.Name == link.InputChannel.Name && p.input != nil {
			select {
			case p.input <- s:
				return nil
			default:
			}
		} else if o := p.streams[ch.Name]; o != nil && !m.streams[ch.Name+"/"+id] {
			m.streams[ch.Name+"/"+id] = true
			receive(s, o)
			return nil
		}
		return m.broke("it opened a stream %s that has no place here", ch.Name)
	}
	switch ch.Name {
	case link.OutputChannel.Name, link.ErrorChannel.Name:
		if id != link.MainExec || !m.state.start || m.streams[ch.Name] || m.terminal() && ch.Name == link.ErrorChannel.Name {
			break
		}
		m.streams[ch.Name] = true
		o := m.out
		if ch.Name == link.ErrorChannel.Name {
			o = m.err
		}
		receive(s, o)
		return nil
	case link.InputChannel.Name:
		// Only a program with a terminal was given an input.
		if id != link.MainExec || !m.state.start || m.streams[ch.Name] || !m.terminal() {
			break
		}
		m.streams[ch.Name] = true
		go func() {
			_, _ = io.Copy(s, m.cfg.main.from)
			_ = s.CloseWrite()
			_ = m.cfg.main.from.CloseWithError(errNoInput) // the program takes no more
		}()
		return nil
	case link.ReportsChannel.Name:
		if m.reports {
			break
		}
		m.reports = true
		_ = s.CloseWrite()
		go m.readReports(s)
		return nil
	case link.SignChannel.Name:
		if m.cfg.sign == nil || !m.state.configure {
			break
		}
		go m.cfg.sign(context.Background(), s) // the end of the link ends the stream, and that the question
		return nil
	case link.TunnelChannel.Name:
		// Before configure there is no network.
		if !m.state.configure {
			break
		}
		// Take is called here, in the order of Accept: the newest stream is the one that carries.
		t := m.cfg.tunnel()
		if t == nil {
			break
		}
		if t.Take(s) != nil {
			return nil // it is over already, and the guest opens the next one
		}
		go func() {
			if err := t.Carry(s); errors.Is(err, link.ErrChannel) {
				m.fail(err)
			}
		}()
		return nil
	}
	return m.broke("it opened a stream %s that has no place here", ch.Name)
}

func (m *machine) readReports(s *link.Stream) {
	defer func() { _ = s.Close() }()
	last := uint64(0)
	for {
		msg, err := link.ReadMessage(s, link.ReportsChannel, link.GuestSide)
		if errors.Is(err, link.ErrChannel) {
			m.fail(err)
			return
		}
		if err != nil {
			return
		}
		// The count only grows. One that falls says nothing true, and is not worth a run.
		if d, ok := msg.(link.Drops); ok && d.Packets > last {
			last = d.Packets
			m.cfg.drops(last)
		}
		if say, ok := msg.(link.Mode); ok && m.cfg.mode != nil {
			m.cfg.mode(say.Mode)
		}
	}
}

// Put implements run.Guest.
func (m *machine) Put(ctx context.Context, name run.InputName, r io.Reader) error {
	switch name {
	case run.InputFiles:
		said, err := m.files.Put(ctx, r)
		m.mu.Lock()
		said.Actor = m.sender
		m.mu.Unlock()
		return m.moved(ctx, said, err)
	case run.InputPrompt:
		if m.cfg.agent == nil {
			break
		}
		b, err := io.ReadAll(io.LimitReader(r, maxAgentPrompt+1))
		if err != nil {
			return err
		}
		m.mu.Lock()
		m.prompt = string(b)
		m.mu.Unlock()
		return nil
	case run.InputEnvironment:
		return m.putEnvironment(r)
	}
	return &run.Error{Code: run.NotOffered, Message: "The machine does not take this input.", Details: map[string]any{"member": "inputs." + string(name)}}
}

func (m *machine) putEnvironment(r io.Reader) error {
	b, err := io.ReadAll(io.LimitReader(r, run.MaxEnvironmentBytes+1))
	if err != nil {
		return err
	}
	if len(b) > run.MaxEnvironmentBytes {
		return errors.New("keeper: the environment is too large")
	}
	e, err := run.ParseEnvironment(b)
	if err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.env = e.Variables
	return nil
}

// sentBy says who sent the upload, for the record of the files that came in.
func (m *machine) sentBy(a run.Actor) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.sender = &a
}

// Clone implements run.Guest. The rule that allows it is there only for it.
func (m *machine) Clone(ctx context.Context, in run.FilesInput) error {
	in.KubernetesSecret = nil // the machine is not told that there is a login: the injector adds it
	ctx, stop := context.WithCancelCause(ctx)
	defer stop(nil)
	go func() {
		select {
		case why := <-m.cfg.refusal: // the machine would only see its requests fail, again and again
			stop(why)
		case <-ctx.Done():
		}
	}()
	said, err := m.files.Clone(ctx, in)
	var no *run.Error
	if errors.As(context.Cause(ctx), &no) {
		return no
	}
	return m.moved(ctx, said, errors.Join(err, m.cfg.cloned(ctx)))
}

// Base implements run.Guest.
func (m *machine) Base(ctx context.Context) error {
	return m.moved(ctx, run.Record{}, m.files.Base(ctx))
}

// moved writes the record of files that came in, and ends the link of a guest that broke the protocol.
func (m *machine) moved(ctx context.Context, r run.Record, err error) error {
	if errors.Is(err, link.ErrChannel) {
		return m.broke("files: %w", err)
	}
	if err != nil || r.Kind == "" {
		return err
	}
	return m.cfg.record(ctx, r)
}

// baseEnv is what every program gets: the user agent of the image contract (images/CONTRACT.md). The
// variables of the run come over it.
var baseEnv = map[string]string{
	"HOME": "/home/agent", "USER": "agent", "LOGNAME": "agent", "SHELL": "/bin/bash",
	"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
	"LANG": "C.UTF-8",
	// The folder of the run is a volume, which belongs to root, and git refuses a repository in a folder of somebody else.
	"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "safe.directory", "GIT_CONFIG_VALUE_0": DefaultDir,
}

// environment is what a program of the run starts with. The placeholder of a secret stands over a variable of the
// same name from the run.
func (m *machine) environment() map[string]string {
	env := maps.Clone(baseEnv)
	m.mu.Lock()
	maps.Copy(env, m.env)
	m.mu.Unlock()
	if m.cfg.placeholders != nil {
		maps.Copy(env, m.cfg.placeholders())
	}
	if m.cfg.sign != nil {
		env["SSH_AUTH_SOCK"], env["GIT_CONFIG_SYSTEM"] = link.SignSocket, link.SignGitConfig
	}
	return env
}

// Start implements run.Guest.
func (m *machine) Start(ctx context.Context, p run.Program) error {
	if m.cfg.main != nil && m.cfg.main.starting != nil {
		if err := m.cfg.main.starting(ctx); err != nil {
			return err
		}
	}
	env := m.environment()
	msg := link.Start{ID: link.MainExec, Argv: p.Argv, Dir: p.Cwd, Root: m.root.Load()}
	if m.terminal() {
		msg.Input = true
		close(m.err.ended) // a terminal has one output
	}
	m.mu.Lock()
	m.state.start = true
	size := m.size
	m.mu.Unlock()
	if msg.Input {
		msg.Terminal = &size
	}
	if a := m.cfg.agent; a != nil {
		m.mu.Lock()
		prompt := m.prompt
		m.mu.Unlock()
		s, err := a.start(prompt, env)
		if err != nil {
			return err
		}
		if msg.Form, err = a.formFor(s.Environment); err != nil {
			return err
		}
		msg.Argv, env = s.Argv, s.Environment
	}
	if msg.Dir == "" {
		msg.Dir = DefaultDir
	}
	if a := m.cfg.agent; a != nil {
		var err error
		if msg.Files, err = a.rootFiles(msg.Dir); err != nil {
			return err
		}
	}
	for _, k := range slices.Sorted(maps.Keys(env)) {
		msg.Env = append(msg.Env, k+"="+env[k])
	}
	if err := m.send(msg); err != nil {
		return err
	}
	answer, err := wait(ctx, m, m.started)
	if err = errors.Join(err, answer); err != nil {
		return err
	}
	if now := m.wanted(); now != size {
		m.resize(now)
	}
	if m.cfg.checkpoints != nil {
		m.check()
	}
	return nil
}

// terminal says whether the run's own program has one.
func (m *machine) terminal() bool { return m.cfg.main != nil && m.cfg.main.terminal }

func (m *machine) wanted() link.Size {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.size
}

// resize gives the terminal of the run's own program a size. One that comes before the program is the size of its start.
func (m *machine) resize(size link.Size) {
	m.mu.Lock()
	m.size = size
	runs := m.state.answered && !m.state.exited
	m.mu.Unlock()
	if runs {
		_ = m.send(link.Resize{ID: link.MainExec, Size: size}) // a link that is gone ends the run elsewhere
	}
}

// check makes checkpoints until the run ends or the machine is lost.
func (m *machine) check() {
	ctx, cancel := context.WithCancel(context.Background())
	over := make(chan struct{})
	m.mu.Lock()
	m.checking.stop, m.checking.over = cancel, over
	m.mu.Unlock()
	go func() {
		select {
		case <-m.lost:
			cancel()
		case <-ctx.Done():
		}
	}()
	go func() {
		defer close(over)
		defer cancel()
		m.cfg.checkpoints(ctx)
	}()
}

// checked ends the checkpoints, so that none of them comes after the result.
func (m *machine) checked(ctx context.Context) error {
	m.mu.Lock()
	stop, over := m.checking.stop, m.checking.over
	m.mu.Unlock()
	if stop == nil {
		return nil
	}
	stop()
	select {
	case <-over:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Wait implements run.Guest.
func (m *machine) Wait(ctx context.Context) (run.Exit, error) {
	if _, err := wait(ctx, m, m.exited); err != nil {
		return run.Exit{}, err
	}
	// The end of the output can come after the end of the program. The time for it is short, and what
	// came until then is told as what it is: bytes with no digest, since there may be more.
	late, cancel := context.WithTimeout(ctx, drainWait)
	defer cancel()
	for _, o := range []*output{m.out, m.err} {
		select {
		case <-o.ended:
		case <-m.lost:
		case <-late.Done():
		}
	}
	if err := ctx.Err(); err != nil {
		return run.Exit{}, err
	}
	e := run.Exit{Stdout: m.out.total(), Stderr: m.err.total(), StdoutKept: m.out.cut(), StderrKept: m.err.cut()}
	e.Status, e.Signal = statusOf(m.exit)
	if m.cfg.main != nil {
		why := endExited
		if e.Signal != "" {
			why = endSignal
		}
		_ = m.cfg.main.from.CloseWithError(errNoInput)
		m.cfg.main.finish(why, e)
	}
	return e, nil
}

// Stop implements run.Guest. The guest takes one stop; a second call waits for the same answer. When it returns
// without an error, the closing of every exec is recorded.
func (m *machine) Stop(ctx context.Context, grace time.Duration) error {
	m.mu.Lock()
	first := !m.state.stop
	m.state.stop = true
	alone := m.state.exited
	m.mu.Unlock()
	var by *run.Actor
	if !alone && m.cfg.endedBy != nil {
		by = m.cfg.endedBy() // a program that ended by itself has nobody who ended the run
	}
	m.execs.close("over", endRunEnded, by)
	if err := m.checked(ctx); err != nil {
		return err
	}
	if first {
		if err := m.send(link.Stop{GraceSeconds: int(grace / time.Second)}); err != nil {
			return err
		}
	}
	if _, err := wait(ctx, m, m.stopped); err != nil {
		return err
	}
	recorded := make(chan struct{})
	go func() {
		m.execs.active.Wait()
		close(recorded)
	}()
	select {
	case <-recorded:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Cut implements run.Guest. It ends every exec, every shell and every transfer. The run's own program goes on,
// and its streams go into the keeper and no further.
func (m *machine) Cut(_ context.Context, cut bool) error {
	if cut {
		m.execs.close("cut", endStopped, &run.Actor{Kind: "system", VouchedBy: "cluster"})
	} else {
		m.execs.open()
	}
	return nil
}

// Collect implements run.Guest.
func (m *machine) Collect(ctx context.Context, want run.ResultRequest, put func(run.PartName, io.Reader) error) error {
	r, err := m.files.Collect(ctx, want, put)
	// What was left out is told also when a part failed, so not through moved.
	if r.Kind != "" && !errors.Is(err, link.ErrChannel) {
		err = errors.Join(err, m.cfg.record(ctx, r))
	}
	return m.moved(ctx, run.Record{}, err)
}

// Close implements run.Guest.
func (m *machine) Close(ctx context.Context) error {
	m.fault.Do(func() { close(m.lost) }) // an end in order: there is no reason to tell
	done := make(chan error, 1)
	go func() { done <- m.link.Close() }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func signalName(n int) string {
	// The numbers of Linux on amd64 and arm64.
	names := []string{
		1: "HUP", 2: "INT", 3: "QUIT", 4: "ILL", 5: "TRAP", 6: "ABRT", 7: "BUS", 8: "FPE", 9: "KILL", 10: "USR1",
		11: "SEGV", 12: "USR2", 13: "PIPE", 14: "ALRM", 15: "TERM", 24: "XCPU", 25: "XFSZ", 31: "SYS",
	}
	if n < len(names) && names[n] != "" {
		return "SIG" + names[n]
	}
	return "SIG" + strconv.Itoa(n)
}
