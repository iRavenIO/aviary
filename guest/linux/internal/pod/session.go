package pod

import (
	"context"
	"errors"
	"fmt"
	"net"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/podfiles"
)

// Times and limits. Tests change them in a Config.
const (
	// defaultWait is how long the guest waits for a new keeper once it lost its own. The operator needs to
	// notice, to schedule a pod and to start it.
	defaultWait = 10 * time.Minute
	// defaultLinks is how many links the guest tries in that time.
	defaultLinks = 20
	// defaultGrace is how long a program may take to end when its keeper is gone or the pod ends. Kubernetes
	// gives a pod 30 seconds.
	defaultGrace = 10 * time.Second
	// defaultReport is the time between two looks at the filter's counter.
	defaultReport = 15 * time.Second
	// killTime is how long the kernel may take to end killed processes.
	killTime = 10 * time.Second
	// lastReport is how long the last report may hold up the answer to a stop.
	lastReport = 2 * time.Second
	// lastWord is how long the guest leaves a keeper to hear the end before it closes the link by itself.
	lastWord = 2 * time.Second
	// firstPause is the pause before the second link; each next pause is twice as long, up to maxPause.
	firstPause = time.Second
	maxPause   = 30 * time.Second
)

// Config is what a Guest needs.
type Config struct {
	// Dial makes a new link to the keeper. The first connection may still be on its way when it returns.
	Dial    func() (*link.Link, error)
	Machine Machine
	Version string
	// Logf writes to the log of the container. It gets no text of the program and no secret.
	Logf func(format string, args ...any)

	Wait, Grace, Report, Pause time.Duration // zero: as above
	Links                      int
	// Settle is the clock of the wait for the rule of the network.
	Settle link.Pace

	// Files is the command that does one request about files: this program with FilesCommand.
	Files []string
	// State is the folder of the guest program, which the program cannot enter.
	State string
}

// Guest speaks for one pod during its whole life.
type Guest struct {
	cfg Config

	mu       sync.Mutex
	stopping bool // nothing starts any more
	ended    bool // a link was lost: only what is left can still be fetched
	built    bool
	ids      map[string]*program // every id that was started; nil once it is over
	running  int
	started  bool // a program was started: the base is what it is
	filling  int  // clones and bases on their way, before the first program

	transfers chan struct{}  // one for each request about files that runs
	moving    sync.Mutex     // one at a time of what writes files, and of results
	base      *podfiles.Base // under moving
	sha256    string         // the folder of a clone that names files with SHA-256; under moving

	killAt time.Time // when what is left gets SIGKILL

	// Of these, one is added under mu and only while stopping is false.
	building sync.WaitGroup // a configure on its way
	starts   sync.WaitGroup // starts that have not come to an end yet
	exits    sync.WaitGroup // programs whose end was not sent yet

	phaseMu sync.Mutex
	phase   phase

	stop sync.Once
	gone error         // the result of stop
	over chan struct{} // closed when no process of the program is left

	standMu sync.Mutex    // held while processes are made to stand still or to go on
	goesOn  chan struct{} // closed when they go on; nil while they do; under mu

	halt    context.Context // ends when nothing may start any more
	haltNow context.CancelFunc
}

// errLeft says that processes of the program outlived SIGKILL.
var errLeft = errors.New("the processes of the program did not end")

// NewGuest checks nothing and starts nothing.
func NewGuest(cfg Config) *Guest {
	set := func(v *time.Duration, def time.Duration) {
		if *v == 0 {
			*v = def
		}
	}
	set(&cfg.Wait, defaultWait)
	set(&cfg.Grace, defaultGrace)
	set(&cfg.Report, defaultReport)
	set(&cfg.Pause, firstPause)
	if len(cfg.Files) == 0 {
		cfg.Files = []string{"/proc/self/exe", FilesCommand}
	}
	if cfg.State == "" {
		cfg.State = StateFolder
	}
	if cfg.Links == 0 {
		cfg.Links = defaultLinks
	}
	g := &Guest{cfg: cfg, ids: map[string]*program{}, over: make(chan struct{}), transfers: make(chan struct{}, maxTransfers)}
	g.halt, g.haltNow = context.WithCancel(context.Background())
	return g
}

// Run serves the first link, and when that is lost ends the program and waits for another keeper that fetches
// what is left. It returns nil when a keeper closed its link or ctx ended. No process of the program is left
// then. After an error some may be: the caller ends the pod.
func (g *Guest) Run(ctx context.Context) error {
	defer g.haltNow()
	err := g.serveOne(ctx)
	if left := g.end(g.cfg.Grace); left != nil {
		return left
	}
	if done(ctx, err) {
		return nil
	}
	g.cfg.Logf("the link ended: %v; waiting for another keeper", err)
	g.mu.Lock()
	g.ended = true
	g.mu.Unlock()

	ctx, cancel := context.WithTimeout(ctx, g.cfg.Wait)
	defer cancel()
	pause := g.cfg.Pause
	for range g.cfg.Links {
		select {
		case <-ctx.Done():
			return errors.Join(errors.New("no other keeper came"), err)
		case <-time.After(pause):
		}
		pause = min(2*pause, maxPause)
		if err = g.serveOne(ctx); done(ctx, err) {
			return nil
		}
	}
	return errors.Join(errors.New("too many links"), err)
}

// done says whether a link ended as planned.
func done(ctx context.Context, err error) bool {
	var end *link.EndedError
	return errors.Is(err, link.ErrClosed) && errors.Is(ctx.Err(), context.Canceled) ||
		errors.As(err, &end) && end.Code == link.EndClosed
}

// serveOne makes a link and serves it until it ends. It gives why it ended, never nil.
func (g *Guest) serveOne(ctx context.Context) error {
	l, err := g.cfg.Dial()
	if err != nil {
		return err
	}
	s := &session{guest: g, link: l}
	s.ctx, s.cancel = context.WithCancelCause(context.Background())
	defer s.cancel(nil)
	stopped := make(chan struct{})
	defer close(stopped)
	go func() {
		select {
		case <-ctx.Done():
			// The pod ends. The keeper hears how the programs ended before the link closes.
			if g.end(g.cfg.Grace) == nil {
				go func() { g.exits.Wait(); s.send(link.Stopped{}) }()
				select {
				case <-l.Done():
				case <-time.After(lastWord):
				}
			}
			_ = l.Close()
		case <-l.Done():
		case <-stopped:
		}
	}()
	go func() {
		<-l.Done()
		s.cancel(l.Err())
	}()
	go s.acceptFrames()
	s.acceptMain()
	<-l.Done()
	s.wg.Wait()
	return l.Err()
}

// session is the service of one link.
type session struct {
	guest  *Guest
	link   *link.Link
	ctx    context.Context // ends with the link
	cancel context.CancelCauseFunc
	wg     sync.WaitGroup

	sendMu  sync.Mutex
	control *link.Stream

	reportMu sync.Mutex
	reports  *link.Stream
	reported uint64

	signs atomic.Uint64 // the questions for a signature so far
}

// fault ends the link because the keeper broke the protocol. It does not wait, since a goroutine of the link
// may be what called it.
func (s *session) fault(why string) {
	s.guest.cfg.Logf("the keeper broke the protocol: %s", why)
	go func() { _ = s.link.Refuse() }()
}

func (s *session) acceptFrames() {
	if _, err := s.link.Accept(s.ctx, link.Frames); err == nil {
		s.fault("it opened a stream beside the tunnel")
	}
}

func (s *session) acceptMain() {
	for {
		stream, err := s.link.Accept(s.ctx, link.Main)
		if err != nil {
			return
		}
		ch, _, err := stream.Channel()
		switch {
		case err != nil:
			s.fault("an unknown stream")
			return
		case ch == link.ControlChannel && s.control == nil:
			s.sendMu.Lock()
			s.control = stream
			s.sendMu.Unlock()
			s.wg.Add(1)
			go s.read()
		case ch == link.FilesChannel && s.control != nil:
			go s.files(stream)
		default:
			s.fault("a stream out of order")
			return
		}
	}
}

func (s *session) send(m link.Message) {
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	if s.control == nil {
		return
	}
	if err := link.WriteMessage(s.control, m); err != nil && s.link.Err() == nil {
		s.guest.cfg.Logf("a message could not be sent: %v", err)
	}
}

// read takes the keeper's messages. It never waits for a program, so a stop is always read.
func (s *session) read() {
	defer s.wg.Done()
	g := s.guest
	g.mu.Lock()
	ended := g.ended
	g.mu.Unlock()
	kernel, boot := link.ThisKernel()
	s.send(link.Hello{Contract: link.ContractVersion, Version: g.cfg.Version, Ended: ended, Kernel: kernel, BootID: boot})
	g.tell(phaseStarted)
	configured := false
	for {
		m, err := link.ReadMessage(s.control, link.ControlChannel, link.KeeperSide)
		if err != nil {
			if s.link.Err() == nil {
				s.fault("a control message: " + err.Error())
			}
			return
		}
		switch m := m.(type) {
		case link.Configure:
			if configured || ended {
				s.fault("a second configure")
				return
			}
			configured = true
			if m.ResumeSeconds > 0 {
				s.link.SetResume(time.Duration(m.ResumeSeconds) * time.Second)
			}
			g.mu.Lock()
			stopping := g.stopping
			if !stopping {
				g.building.Add(1)
			}
			g.mu.Unlock()
			if stopping {
				s.send(link.Configured{Error: "the run is ending"})
				continue
			}
			go s.configure(m)
		case link.Start:
			if !s.start(m) {
				return
			}
		case link.Signal:
			p, ok := g.program(m.ID)
			if !ok {
				s.fault("a signal for a program that was not started")
				return
			}
			if p != nil {
				p.signal(signals[m.Signal])
			}
		case link.Resize:
			p, ok := g.program(m.ID)
			if !ok {
				s.fault("a size for a program that was not started")
				return
			}
			if p != nil {
				p.resize(m.Size)
			}
		case link.Halt:
			g.standStill(m.On)
		case link.Stop:
			go s.stop(time.Duration(m.GraceSeconds) * time.Second)
		default:
			s.fault("a message of no use")
			return
		}
	}
}

// settle waits until the network rule of the pod is there, as the probe does: until the canary and the probes that are not
// at the keeper's address are all closed. An address elsewhere can stay open for good, such as one on the pod's own node.
// So when the time is over, only an open canary says that the rule is late; the keeper judges what the tries find.
func (g *Guest) settle(m link.Configure) bool {
	host := func(a string) string { h, _, _ := net.SplitHostPort(a); return h }
	others := slices.DeleteFunc(slices.Clone(m.Probes), func(a string) bool { return host(a) == host(m.Canary) })
	canary := 0 // closed tries in a row
	all := func() bool {
		if !g.cfg.Machine.CanaryClosed(g.halt, m.Canary) {
			canary = 0
			return false
		}
		canary++
		return len(others) == 0 || len(g.cfg.Machine.Probe(g.halt, others)) == 0
	}
	return g.cfg.Settle.Settle(g.halt, all) || g.halt.Err() == nil && canary >= link.CanaryTries
}

// configure builds the machine. The probes come first: nothing of the program is there yet, and the filter
// would hide what they look for.
func (s *session) configure(m link.Configure) {
	g := s.guest
	defer g.building.Done()
	if m.Canary != "" && !g.settle(m) {
		if g.halt.Err() != nil {
			s.send(link.Configured{Error: "the run is ending"})
			return
		}
		s.send(link.Configured{Error: "the network rule was not in force in time", RuleLate: true})
		return
	}
	reached := g.cfg.Machine.Probe(g.halt, m.Probes)
	dev, err := g.cfg.Machine.Build(g.halt, m)
	if err != nil {
		g.cfg.Logf("the machine cannot be built: %v", err)
		s.send(link.Configured{Reached: reached, Error: short(err)})
		return
	}
	t := &tunnel{dev: dev}
	lost := func(err error) {
		if err != nil {
			// Without the device nothing is certain about the network. The link ends, and with it the program.
			g.cfg.Logf("the network device failed: %v", err)
			_ = s.link.Close()
		}
	}
	go func() { lost(t.pump()) }()
	ready := make(chan struct{})
	network, down := context.WithCancel(s.ctx)
	go func() {
		defer down()
		select {
		case <-g.over: // nobody is left to use it
		case <-network.Done():
		}
	}()
	go func() {
		lost(t.follow(network, s.link, func() { close(ready) }, func() { s.fault("a packet") }))
	}()
	select {
	case <-ready:
	case <-s.ctx.Done():
		return
	case <-g.halt.Done():
		s.send(link.Configured{Error: "the run is ending"})
		return
	}
	go s.report()
	if m.Sign {
		stop, err := g.cfg.Machine.Signs(g.cfg.Logf, s.sign)
		if err != nil {
			s.send(link.Configured{Reached: reached, Error: short(fmt.Errorf("the socket for signatures: %w", err))})
			return
		}
		context.AfterFunc(s.ctx, stop)
	}
	g.mu.Lock()
	g.built = true
	g.mu.Unlock()
	// An address that answered is no error here. Only the keeper knows which one is the machine's own node, with which a
	// run may start, and nothing starts without its word.
	s.send(link.Configured{Reached: reached})
}

func short(err error) string {
	text := strings.ToValidUTF8(err.Error(), "?")
	return strings.ToValidUTF8(text[:min(len(text), 512)], "")
}

// program gives the program of an id, nil when it is over. ok says whether there was one.
func (g *Guest) program(id string) (p *program, ok bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	p, ok = g.ids[id]
	return p, ok
}

// start takes a Start. It says false when the link ends because of it.
func (s *session) start(m link.Start) bool {
	g := s.guest
	g.mu.Lock()
	_, used := g.ids[m.ID]
	if used || !g.built || g.ended {
		g.mu.Unlock()
		s.fault("a start out of order")
		return false
	}
	why := ""
	switch {
	case g.stopping:
		why = "the run is ending"
	case g.filling > 0:
		why = "the files are still on their way"
	case g.running >= maxRunning:
		why = "too many programs at one time"
	case len(g.ids) >= maxStarts:
		why = "too many programs in this run"
	}
	if why != "" {
		if len(g.ids) < maxStarts {
			g.ids[m.ID] = nil
		}
		g.mu.Unlock()
		go s.send(link.NotStarted{ID: m.ID, Error: why})
		return true
	}
	p := &program{}
	g.ids[m.ID] = p
	g.started = true
	g.running++
	g.starts.Add(1)
	g.exits.Add(1)
	g.mu.Unlock()

	go func() {
		s.run(m, p)
		g.mu.Lock()
		g.ids[m.ID] = nil
		g.running--
		g.mu.Unlock()
	}()
	return true
}

func (s *session) run(m link.Start, p *program) {
	g := s.guest
	var told sync.Once
	defer told.Do(g.exits.Done)
	opened, err := openStreams(g.halt, s.link, m)
	var proc Process
	if len(m.Files) > 0 {
		stop, merr := g.cfg.Machine.Modes(s.mode)
		if merr != nil {
			g.cfg.Logf("no reports of the permission mode: %v", merr) // the run goes on: nothing is decided by them
		} else {
			defer stop()
		}
	}
	if err == nil {
		g.untilItGoesOn()
		if proc, err = g.cfg.Machine.Start(g.halt, m); err != nil {
			opened.reset()
		}
	}
	if err != nil {
		g.starts.Done()
		if g.halt.Err() != nil {
			err = errors.New("the run is ending")
		}
		s.send(link.NotStarted{ID: m.ID, Error: short(err)})
		return
	}
	p.runs(proc)
	g.starts.Done()
	if m.ID == link.MainExec {
		g.tell(phaseReady)
		defer g.tell(phaseOver)
	}
	s.send(link.Started{ID: m.ID})
	serve(proc, opened, func(status, signal int) {
		s.send(link.Exited{ID: m.ID, Status: status, Signal: signal})
		told.Do(g.exits.Done)
	}, func() { s.fault("bytes on an output") })
}

func (s *session) stop(grace time.Duration) {
	if err := s.guest.end(grace); err != nil {
		// Only the end of the pod ends them. Run returns the error, and Init then ends every process.
		_ = s.link.Close()
		return
	}
	s.guest.exits.Wait()
	// The counter, another report on its way, or a keeper that does not read can all take for ever. What waits
	// there ends with the link at the latest.
	ctx, cancel := context.WithTimeout(s.ctx, lastReport)
	defer cancel()
	reported := make(chan struct{})
	go func() {
		defer close(reported)
		s.drops(ctx)
	}()
	select {
	case <-reported:
	case <-ctx.Done():
	}
	s.send(link.Stopped{})
}

// end ends every process of the program and lets nothing start any more. Of several calls the one that kills
// first counts, and each returns when all is over.
func (g *Guest) end(grace time.Duration) error {
	g.mu.Lock()
	g.stopping = true
	if at := time.Now().Add(grace); g.killAt.IsZero() || at.Before(g.killAt) {
		g.killAt = at
	}
	g.mu.Unlock()
	g.stop.Do(func() {
		g.tell(phaseOver)
		g.haltNow()
		// A start that is under way ends, or its process is there to be ended.
		g.building.Wait()
		g.starts.Wait()
		if g.gone = g.endAll(); g.gone == nil {
			close(g.over)
		}
	})
	return g.gone
}

// standStill stops every process of the run, or lets all go on. One that was made while the others were stopped is found at the
// next look.
func (g *Guest) standStill(on bool) {
	g.standMu.Lock()
	defer g.standMu.Unlock()
	g.mu.Lock()
	stands := g.goesOn != nil
	if on == stands || on && g.stopping {
		g.mu.Unlock()
		return
	}
	if !on {
		close(g.goesOn)
		g.goesOn = nil
		g.mu.Unlock()
		if err := g.cfg.Machine.Halt(false); err != nil {
			g.cfg.Logf("the processes do not go on: %v", err)
		}
		return
	}
	until := make(chan struct{})
	g.goesOn = until
	g.mu.Unlock()
	if err := g.cfg.Machine.Halt(true); err != nil {
		g.cfg.Logf("a process does not stand still: %v", err)
	}
	go func() {
		t := time.NewTicker(standLook)
		defer t.Stop()
		for {
			select {
			case <-until:
				return
			case <-t.C:
			}
			g.standMu.Lock()
			select {
			case <-until:
			default:
				_ = g.cfg.Machine.Halt(true)
			}
			g.standMu.Unlock()
		}
	}()
}

// standLook is the time between two looks for processes that do not stand still yet.
const standLook = time.Second

// untilItGoesOn waits while the run stands still, or until nothing may start any more.
func (g *Guest) untilItGoesOn() {
	g.mu.Lock()
	until := g.goesOn
	g.mu.Unlock()
	if until != nil {
		select {
		case <-until:
		case <-g.halt.Done():
		}
	}
}

func (g *Guest) endAll() error {
	none := func(sig syscall.Signal) bool { return errors.Is(g.cfg.Machine.SignalAll(sig), syscall.ESRCH) }
	gone := none(syscall.SIGTERM)
	g.standStill(false) // what stands still takes the signal only when it goes on
	if gone {
		return nil
	}
	const look = 20 * time.Millisecond
	for {
		g.mu.Lock()
		late := !time.Now().Before(g.killAt)
		g.mu.Unlock()
		if late {
			break
		}
		if none(0) {
			return nil
		}
		time.Sleep(look)
	}
	// Again and again, since a process can start another between two looks.
	for until := time.Now().Add(killTime); time.Now().Before(until); time.Sleep(look) {
		if none(syscall.SIGKILL) {
			return nil
		}
	}
	g.cfg.Logf("%v", errLeft)
	return errLeft
}

// report tells the keeper from time to time what the filter threw away.
func (s *session) report() {
	tick := time.NewTicker(s.guest.cfg.Report)
	defer tick.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-tick.C:
			s.drops(s.ctx)
		}
	}
}

func (s *session) drops(ctx context.Context) {
	s.reportMu.Lock()
	defer s.reportMu.Unlock()
	s.guest.mu.Lock()
	built := s.guest.built && !s.guest.ended
	s.guest.mu.Unlock()
	if !built {
		return
	}
	n, err := s.guest.cfg.Machine.Drops(ctx)
	if err != nil {
		if ctx.Err() == nil {
			s.guest.cfg.Logf("the filter's counter cannot be read: %v", err)
		}
		return
	}
	if n == s.reported {
		return
	}
	if s.tell(ctx, link.Drops{Packets: n}) {
		s.reported = n
	}
}

// mode tells the keeper the permission mode of the agent.
func (s *session) mode(mode string) {
	s.reportMu.Lock()
	defer s.reportMu.Unlock()
	s.tell(s.ctx, link.Mode{Mode: mode})
}

// sign asks the keeper for the reply to one message of an SSH agent. nil: there is none.
func (s *session) sign(ctx context.Context, message []byte) []byte {
	stream, err := s.link.OpenChannel(ctx, link.SignChannel, strconv.FormatUint(s.signs.Add(1), 10))
	if err != nil {
		return nil
	}
	defer func() { _ = stream.Close() }()
	// The keeper sees the end of the stream, and takes its question back.
	defer context.AfterFunc(ctx, func() { _ = stream.Close() })()
	if link.WriteSigned(stream, message) != nil {
		return nil
	}
	reply, err := link.ReadSigned(stream)
	if errors.Is(err, link.ErrChannel) {
		s.fault("an answer about a signature")
	}
	if err != nil {
		return nil
	}
	return reply
}

// tell sends one report. The caller holds reportMu.
func (s *session) tell(ctx context.Context, m link.Message) bool {
	if s.reports == nil {
		stream, err := s.link.OpenChannel(ctx, link.ReportsChannel, "")
		if err != nil {
			return false
		}
		s.reports = stream
		go onlyReceives(stream, func() { s.fault("bytes on the reports") })
	}
	return link.WriteMessage(s.reports, m) == nil
}

// String keeps the parts of a Way out of a log.
func (w Way) String() string { return fmt.Sprintf("the link to %s", w.Keeper) }
