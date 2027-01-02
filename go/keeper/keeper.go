package keeper

import (
	"cmp"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// Config is what a keeper needs for its one run.
type Config struct {
	Request run.Request
	Run     run.Run

	// Identity is the key of this keeper for this run, and Guest the pin of the machine's.
	Identity tls.Certificate
	Guest    link.Pin
	// Listener takes the connections of the machine. It is the only way in.
	Listener net.Listener

	// Connect gives the connections to the helpers: pod.Open in the keeper pod.
	Connect func(context.Context) (*pod.Conns, error)
	// MAC is the address of the machine's network device, as av-netstack was told.
	MAC string

	// Walls says how wall 3 is proven. Its Identity is the keeper's.
	Walls WallsConfig
	// Blocked are the ranges of the cluster that no request may reach, whatever a policy opens.
	Blocked []netip.Prefix

	// ClusterPolicy is the document of the ClusterPolicy. nil: it has none.
	ClusterPolicy *run.PolicyDocument
	// Countries carries out run.network.blockCountries. nil: a run under such a rule is refused.
	Countries Countries
	// Exceptions are the services of the cluster that this run may reach, and Closed the addresses that none of them
	// opens: the API server and the nodes.
	Exceptions []Exception
	Closed     []netip.Prefix
	// SharedNode says that the cluster lets a machine below the level vm and its keeper share a node.
	SharedNode bool
	// Isolation is set for a run at the level vm, and Root when the ClusterPolicy grants root there.
	Isolation *Isolation
	Root      bool
	// OwnNode is the address of this keeper's node, OwnAddress the one of its pod, and CoreHost the core by its name.
	OwnNode    string
	OwnAddress netip.Addr
	CoreHost   string
	// Resolve finds the addresses of CoreHost. nil: the resolver of the pod.
	Resolve func(context.Context, string) ([]netip.Addr, error)

	// Session has the connections of the core for the calls that need the living machine: session.FromCore. nil: none.
	Session net.Listener

	// Core takes the records of the run. A record that it does not take in time cuts the run off.
	Core Core
	// Agents is the folder of the agents' definitions. Their hook sets are in the folder hook-sets beside it. Empty: only
	// commands run here.
	Agents string
	// Flush is how long the end of the run may take at most, from when it was asked for or the program was over until the
	// core has everything. 0: the grace period of the pod without a reserve. Stall is how long it waits for a core
	// that makes no progress. 0: two minutes.
	Flush, Stall time.Duration

	// Number is above 1 for a keeper that comes after another one of the same run; see [Succeed].
	Number int
	// TakeOver is how long such a keeper waits for the machine. 0: two minutes. A guest that lost its keeper tries again
	// at least every 30 seconds.
	TakeOver time.Duration

	Dir         string // of the records, the output and the result; it must be new
	LogBytes    int64  // the most bytes of records
	OutputBytes int64  // the most bytes that are kept of each output
	// VolumeBytes is the size of the volume that Dir is on. Uploads and results get what the log and the output leave of
	// it: a volume that is full takes the whole pod with it, and the log too.
	VolumeBytes int64
	Prepared    time.Time // when the place had everything for this keeper ready; zero: it does not say
	MostMinutes int       // the longest limit of a run here

	Limits run.Limits
	// Checkpoint is the time between two checkpoints of the changes. 0: five minutes. Below 0: none.
	Checkpoint time.Duration
	// Resume is how long a broken link may take to come back.
	Resume time.Duration

	standbyAfter time.Duration // for tests: how long the line may be broken before the program stands still
}

// Keeper drives one run.
type Keeper struct {
	cfg      Config
	driver   *run.Driver
	link     *link.Link
	machine  *machine
	walls    *Walls
	gateway  *gateway
	store    *store
	sender   *sender
	calls    *calls
	policy   settings
	rules    *rules
	controls *controls
	quiet    context.CancelFunc // ends the sender
	files    []io.Closer
}

// check refuses what this keeper cannot do yet, before anything is made.
func (c Config) check() error {
	r := c.Request
	for _, s := range r.Secrets { // before a person sends the key of one that cannot be carried out
		if _, err := shapeOf(s); err != nil {
			return err
		}
	}
	switch {
	case c.Run.Level == levelVM && (c.Isolation == nil || c.Isolation.RuntimeClass == "" || !slices.ContainsFunc(c.Isolation.Nodes, func(n NodeKernel) bool { return n.MayRun })):
		return errors.New("keeper: a run at the level vm, and nothing is said of its place")
	case wantsRoot(r) && c.Run.Level != levelVM:
		return refused("settings", keyUser+": root is given only at the level vm, where the machine is a VM of its own.")
	case wantsRoot(r) && r.Program.Kind == run.KindAgent:
		return refused("settings", keyUser+": an agent does not start as root here.")
	case wantsRoot(r) && !c.Root:
		return refused("settings", keyUser+": the ClusterPolicy gives no root.")
	case c.Number > 1:
		return errors.New("keeper: the run had a keeper already, and its program does not start again")
	case len(c.Blocked) == 0:
		return errors.New("keeper: the ranges of the cluster are not named")
	case slices.ContainsFunc(c.Blocked, func(p netip.Prefix) bool { return !p.IsValid() || p.Addr().Is4In6() }):
		return errors.New("keeper: a range of the cluster is not valid")
	case slices.ContainsFunc(c.Closed, func(p netip.Prefix) bool { return !p.IsValid() || p.Addr().Is4In6() }):
		return errors.New("keeper: a closed address of the cluster is not valid")
	case checkExceptions(c.Exceptions, c.Closed) != nil:
		return checkExceptions(c.Exceptions, c.Closed)
	case len(c.Exceptions) > 0 && c.CoreHost == "":
		return errors.New("keeper: the core is not named, so no exception can be opened")
	case c.MostMinutes < 1 || c.MostMinutes > 1440:
		return errors.New("keeper: the longest time of a run is out of range")
	case c.Listener == nil || c.Connect == nil || c.Core == nil || c.LogBytes <= 0 || c.OutputBytes < 0:
		return errors.New("keeper: a part of the configuration is missing")
	}
	return nil
}

// volumeReserve is what the file system and small files take of the volume.
const volumeReserve = 32 << 20

// room is what the log and the output of the program leave of the volume, also when each of them is full.
func (c Config) room() int64 {
	return c.VolumeBytes - c.LogBytes - c.LogBytes/16 - 2*c.OutputBytes - volumeReserve
}

// archive is how large the upload of the run is.
func (c Config) archive() int64 {
	if in := c.Request.Inputs; in != nil && in.Files != nil {
		return in.Files.Bytes
	}
	return 0
}

// unpacked is how much an upload may become, which stands beside it on the volume for a while. Both are gone before the
// program starts, and only at its end the result comes.
func (c Config) unpacked() int64 { return c.room() - c.archive() }

// fit gives the limits of sizes that the volume has room for.
func (c Config) fit() (run.Limits, error) {
	l, room := c.Limits, c.room()
	if c.VolumeBytes <= 0 || room <= 0 {
		return l, errors.New("keeper: the volume has no room beside the log and the output, or its size is not named")
	}
	if c.archive() >= min(l.ArchiveBytes, room) {
		return l, &run.Error{Code: run.TooLarge, Message: "The files of the run are too large for the volume of its keeper.", Details: map[string]any{"limit_bytes": min(l.ArchiveBytes, room)}}
	}
	l.ArchiveBytes, l.ResultBytes = min(l.ArchiveBytes, room), min(l.ResultBytes, room)
	return l, nil
}

// isolationOfRun gives what the guest's kernel is held against, nil below the level vm.
func (c Config) isolationOfRun() *Isolation {
	if c.Run.Level != levelVM {
		return nil
	}
	return c.Isolation
}

// New makes a keeper and begins to listen for the machine. Close ends what Drive did not.
func New(cfg Config) (_ *Keeper, err error) {
	program, err := agentOf(cfg.Request, cfg.Agents)
	if err != nil {
		return nil, err
	}
	if program != nil {
		program.run = cfg.Run.ID
	}
	asked := cfg.Request.Secrets
	if cfg.Request.Secrets, err = program.signIn(asked, cfg.Request.Line, cfg.Request.Settings); err != nil {
		return nil, err
	}
	if err := cfg.check(); err != nil {
		return nil, err
	}
	if cfg.Limits, err = cfg.fit(); err != nil {
		return nil, err
	}
	k := &Keeper{cfg: cfg}
	defer func() {
		if err != nil {
			k.Close()
		}
	}()
	if k.store, err = newStore(cfg.Dir, cfg.LogBytes); err != nil {
		return nil, err
	}
	stdout, out, err := k.store.output("stdout", cfg.OutputBytes)
	if err != nil {
		return nil, err
	}
	k.files = append(k.files, stdout)
	stderr, errOut, err := k.store.output("stderr", cfg.OutputBytes)
	if err != nil {
		return nil, err
	}
	k.files = append(k.files, stderr)
	cfg.Walls.Identity = cfg.Identity
	if k.walls, err = NewWalls(cfg.Walls); err != nil {
		return nil, err
	}
	if k.link, err = link.Keeper(link.Config{Identity: cfg.Identity, Peer: cfg.Guest, Resume: cfg.Resume}); err != nil {
		return nil, err
	}
	k.rules, k.controls = newRules(k), &controls{k: k, agent: program}
	k.gateway = newGateway(cfg.Connect, cfg.Blocked, k.walls, func(helper string, m pod.Message) {
		k.store.helper(helper, m)
		k.rules.saw(helper, m)
		k.controls.saw(m)
		k.gateway.line.signing.saw(m)
	}, k.store.fallen)
	k.gateway.secrets, k.gateway.asked, k.gateway.countries = cfg.Request.Secrets, asked, cfg.Countries
	k.gateway.exceptions, k.gateway.closed, k.gateway.ownAddress, k.gateway.coreHost = cfg.Exceptions, cfg.Closed, cfg.OwnAddress, cfg.CoreHost
	k.gateway.tails = program.tails()
	k.gateway.alone = cfg.Request.Interaction == run.InteractionNone
	k.gateway.line = newMacLine(cfg.Request.Line)
	if cfg.standbyAfter != 0 {
		k.gateway.line.patience, k.gateway.line.look = cfg.standbyAfter, cfg.standbyAfter/20
	}
	if cfg.Resolve != nil {
		k.gateway.resolve = cfg.Resolve
	}
	if in := cfg.Request.Inputs; in != nil && in.Files != nil && in.Files.Kind == run.KindGit {
		if k.gateway.clone, err = cloneRules(*in.Files); err != nil {
			return nil, err
		}
		k.gateway.private = in.Files.KubernetesSecret != nil
	}
	files := cfg.Limits
	files.Start = files.Files // each of these steps has the limit of files
	k.walls.opened = func() { k.store.nodeOpened(k.walls.ownNode()) }
	k.store.logLost = k.gateway.frames.logLost
	k.sender = newSender(cfg.Core, k.store, k.gateway.fail)
	k.store.sender = k.sender
	var talk context.Context
	talk, k.quiet = context.WithCancel(context.Background())
	go k.sender.run(talk)
	go k.store.watch(talk)
	k.calls = newCalls(k)
	inMachine := newMachineFiles(k.link, cfg.Dir, files, cfg.unpacked())
	var checking func(context.Context)
	if *run.Wanted(cfg.Request).Changes && cfg.Checkpoint >= 0 {
		checking = func(ctx context.Context) {
			checkpoints{every: cfg.Checkpoint, dir: cfg.Dir, core: cfg.Core, record: k.store.Record}.run(ctx, inMachine)
		}
	}
	k.machine = newMachine(k.link, machineConfig{
		checkpoints: checking,
		isolation:   cfg.isolationOfRun(),
		main:        k.calls.main,
		agent:       program,
		mac:         cfg.MAC, walls: k.walls, resume: cfg.Resume, authority: k.gateway.Authority, drops: k.store.past, mode: k.store.mode, endedBy: func() *run.Actor { return k.driver.EndedBy() },
		tunnel: k.gateway.Tunnel, placeholders: k.gateway.placeholders, cloned: k.gateway.cloned, refusal: k.gateway.refusal, record: k.store.Record,
		files:  inMachine,
		stdout: out, stderr: errOut, outputLost: k.store.outputLost,
	})
	if k.gateway.line.signs() {
		k.machine.cfg.sign = k.sign
	}
	var giveRoot func()
	if wantsRoot(cfg.Request) { // check() let it pass, so it is granted
		giveRoot = k.machine.grantRoot
	}
	var states saver
	var keepState func(context.Context, run.Cause) error
	var restoreState func(context.Context) error
	if program != nil && program.definition.Resumes() {
		states = saver{agent: program, files: inMachine, core: cfg.Core, most: min(cfg.Limits.ResultBytes, cfg.unpacked()), hidden: k.gateway.placeholders,
			settled: k.sender.emptied, record: k.store.Record, resumes: cfg.Request.Resumes}
		keepState = states.keep
		if cfg.Request.Resumes != "" {
			restoreState = states.restore
		}
	}
	var copyFolder func(context.Context, bool) error
	if k.gateway.line.copies() {
		copyFolder = (&liveFolder{k: k}).copy
	}
	k.policy = settings{
		most: cfg.MostMinutes, cluster: cfg.ClusterPolicy, root: giveRoot != nil, agent: program, countries: cfg.Countries,
		level: sharedNodeRule(cfg.Run.Level, cfg.SharedNode, cfg.OwnNode, k.walls.machineNode), began: k.rules.began,
	}
	k.driver, err = run.New(run.Config{
		Keep: keepState, Restore: restoreState, Copy: copyFolder,
		GiveRoot: giveRoot,
		Agents:   program != nil,
		Given:    true, // av-injector reads the values of secrets of the cluster itself
		Clock:    run.SystemClock{}, Guest: k.machine, Gateway: k.gateway, Store: k.store, Policy: k.policy,
		Limits: cfg.Limits, Request: cfg.Request, Run: cfg.Run, Prepared: cfg.Prepared, Greeted: k.machine.greetedAt, Notes: func() []run.Record {
			return slices.Concat(k.machine.notes(), k.walls.notes(), k.guardNotes(), k.secretNotes(), k.gateway.line.notes(cfg.Run.CreatedBy), program.notes())
		},
	})
	if err != nil {
		return nil, err
	}
	go k.gateway.line.tell(talk, k.calls.began, k.store.Record)
	go k.standby(talk)
	if files := uploaded(cfg.Request); files != nil {
		go k.fetchFiles(talk, *files)
	}
	if cfg.Session != nil {
		k.calls.serve(cfg.Session)
	}
	go func() { _ = k.link.Serve(cfg.Listener) }() // it ends with the link, and the link tells why
	return k, nil
}

// Driver is what a server of the run API calls.
func (k *Keeper) Driver() *run.Driver { return k.driver }

// Drive takes the run to its end. When ctx ends, the run is ended in order as one whose keeper is lost.
func (k *Keeper) Drive(ctx context.Context) (run.Run, error) {
	watch, stop := context.WithCancel(ctx)
	defer stop()
	go k.walls.watch(watch)
	// The grace period of the pod runs from the moment on in which the keeper is told to end.
	told := make(chan time.Time, 1)
	defer context.AfterFunc(ctx, func() { told <- time.Now() })()
	r, err := k.driver.Drive(ctx)
	from := time.Now()
	if ctx.Err() != nil {
		from = <-told // the time that the end of the program and the files took is gone
	}
	last, end := context.WithDeadline(context.WithoutCancel(ctx), from.Add(cmp.Or(k.cfg.Flush, run.KeeperGrace-run.KeeperReserve)))
	defer end()
	_ = k.sender.flush(last, cmp.Or(k.cfg.Stall, stallWait)) // LogFault says what is missing
	k.quiet()
	if r.State != run.Completed {
		// The driver knows that the machine was lost, and only the machine knows why.
		err = errors.Join(err, k.machine.why())
	}
	if err != nil {
		err = fmt.Errorf("keeper: the run ended with a fault: %w", err)
	}
	return r, err
}

// Visit says who came to a listener of the keeper and where, when that is what broke the walls.
func (k *Keeper) Visit() *run.Visit {
	select {
	case <-k.walls.Broken():
		return k.walls.fall.visit()
	default:
		return nil
	}
}

// Cause says, with what Drive gave, what kept a run from its start, in a word of [run.EndReport], or nothing. The log has it only for a run
// that began.
func (k *Keeper) Cause(r run.Run, err error) string {
	if r.Failure == nil || r.Failure.Code != "start_failed" {
		return ""
	}
	select {
	case <-k.walls.Broken():
		return k.walls.fall.cause()
	default:
	}
	switch {
	case errors.Is(err, errRuleLate): // the machine itself came through
		return run.CauseRuleLate
	case errors.Is(err, ErrWall):
		return run.CauseWall
	case k.machine.why() != nil:
		return run.CauseMachine
	case isOver(k.gateway.Down()):
		return run.CauseGateway
	}
	return ""
}

func isOver(c <-chan struct{}) bool {
	select {
	case <-c:
		return true
	default:
		return false
	}
}

// LogFault says what is missing of the log after Drive, or nil. It has nothing to do with how the run ended.
func (k *Keeper) LogFault() error { return errors.Join(k.store.fault(), k.gateway.gap()) }

// Refusal gives the code with which the core refused this keeper for good (`restored`, `gone`, `old-keeper` and so on),
// or nothing.
func (k *Keeper) Refusal() string {
	select {
	case <-k.sender.over:
	default:
		return ""
	}
	var f *intake.Fault
	if errors.As(k.sender.why, &f) {
		return f.Code
	}
	return "disagreement"
}

// Close ends everything that is still open.
func (k *Keeper) Close() {
	if k.rules != nil {
		k.rules.asks.end()
	}
	if k.calls != nil {
		k.calls.close()
	}
	if k.link != nil {
		_ = k.link.Close()
	}
	if k.gateway != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = k.gateway.Close(ctx)
	}
	if k.walls != nil {
		k.walls.Close()
	}
	if k.quiet != nil {
		k.quiet()
	}
	if k.store != nil {
		_ = k.store.close()
	}
	for _, f := range k.files {
		_ = f.Close()
	}
	if k.cfg.Listener != nil {
		_ = k.cfg.Listener.Close()
	}
	if k.cfg.Walls.Reports != nil {
		_ = k.cfg.Walls.Reports.Close()
	}
	if k.cfg.Session != nil {
		_ = k.cfg.Session.Close()
	}
}
