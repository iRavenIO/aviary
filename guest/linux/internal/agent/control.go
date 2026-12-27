package agent

import (
	"context"
	"errors"
	"io"
	"maps"
	"net"
	"slices"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/clean"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
)

// controlConn is one host connection on the control channel. Every write
// goes through write, so frames never interleave.
type controlConn struct {
	c  net.Conn
	mu sync.Mutex
}

func (cc *controlConn) send(m proto.Message) error {
	b, err := proto.MarshalFrame(m)
	if err != nil {
		return err
	}
	return cc.write(b)
}

// write writes one encoded frame with one call.
func (cc *controlConn) write(frame []byte) error {
	cc.mu.Lock()
	defer cc.mu.Unlock()
	_, err := cc.c.Write(frame)
	return err
}

// heldAnswer is one answer the host may not have read yet. Answers are numbered from 1 in each run of the agent.
type heldAnswer struct {
	number int64
	kind   string
	frame  []byte
	// sentOn is the connection the answer was last written to in full, or
	// nil.
	sentOn *controlConn
}

// serveControl runs one control connection: hello first, then
// the answers the host may not have read, then the heartbeat, while it reads
// the host's messages. Anything the host sends that proto refuses, run-VM
// messages among them, closes the connection: after a refused frame the
// stream cannot be trusted.
func (a *Agent) serveControl(ctx context.Context, c net.Conn) {
	cc := &controlConn{c: c}
	if !a.attachControl(cc) {
		return
	}
	defer a.detachControl(cc)

	beatCtx, stop := context.WithCancel(ctx)
	defer stop()
	go a.heartbeat(beatCtx, cc)

	frames := proto.NewReader(c)
	for {
		f, err := frames.ReadFrame()
		if errors.Is(err, io.EOF) {
			return
		}
		if err != nil {
			if ctx.Err() == nil {
				a.logf("control channel: closed: %v", err)
			}
			return
		}
		m, err := proto.DecodeHostControlFrame(f)
		if err != nil {
			a.logf("control channel: refused a message, connection closed: %v", err)
			return
		}
		a.confirmAnswers(cc)
		if !a.dispatch(m) {
			return
		}
	}
}

// attachControl says hello on cc, sends it again every answer the host may
// not have read, in order, and makes cc the connection for new answers. The
// hello's NextAnswer is the number of the first answer sent again, so the
// host can drop those it already has. False when a write fails; the answers
// stay kept.
func (a *Agent) attachControl(cc *controlConn) bool {
	hello := a.hello()
	a.replyMu.Lock()
	defer a.replyMu.Unlock()
	a.answersMu.Lock()
	kept := slices.Clone(a.answers)
	hello.NextAnswer = a.answerCount + 1
	if len(kept) > 0 {
		hello.NextAnswer = kept[0].number
	}
	a.answersMu.Unlock()

	if err := cc.send(hello); err != nil {
		a.logf("control channel: cannot send hello: %v", err)
		return false
	}
	for _, h := range kept {
		if err := cc.write(h.frame); err != nil {
			a.logf("control channel: cannot send the kept %s again: %v", h.kind, err)
			return false
		}
		a.markSent(h.number, cc)
	}
	a.control = cc
	return true
}

// markSent records that the answer with number was written to cc in full.
func (a *Agent) markSent(number int64, cc *controlConn) {
	a.answersMu.Lock()
	defer a.answersMu.Unlock()
	for i := range a.answers {
		if a.answers[i].number == number {
			a.answers[i].sentOn = cc
			return
		}
	}
}

// confirmAnswers drops the answers written to cc before a host message
// arrived on it. The host sends a request only after it has read the answer
// to the one before (the build steps run one after another), so a
// host message shows it has read them.
//
// A poweroff can come while a step runs. It confirms the
// answers before it too; the step's own stepResult comes after it and is
// kept.
func (a *Agent) confirmAnswers(cc *controlConn) {
	a.answersMu.Lock()
	defer a.answersMu.Unlock()
	a.answers = slices.DeleteFunc(a.answers, func(h heldAnswer) bool { return h.sentOn == cc })
}

func (a *Agent) detachControl(cc *controlConn) {
	a.replyMu.Lock()
	defer a.replyMu.Unlock()
	if a.control == cc {
		a.control = nil
	}
}

// heartbeat sends a heartbeat every interval until ctx ends. Sequence numbers
// rise across connections of one boot; they start at 1.
func (a *Agent) heartbeat(ctx context.Context, cc *controlConn) {
	t := time.NewTicker(a.beat)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			beat := proto.Heartbeat{Sequence: a.seq.Add(1), Time: time.Now().UnixMicro()}
			if err := cc.send(beat); err != nil {
				// The read loop ends on the closed connection.
				_ = cc.c.Close()
				return
			}
		}
	}
}

// reply sends an answer on the open control connection and keeps it until a
// later host message shows the host has read it.
// Without a connection, or when the write fails, it goes out after the hello
// of the next connection.
//
// An answer that cannot be encoded is never kept, since it could never be
// sent; a manifest is answered with status manifestFailed instead. Validation keeps every valid message within one frame, so
// this is a guard, not a path a valid answer takes.
func (a *Agent) reply(m proto.GuestControl) { a.replyKeptBelow(m, 0) }

// replyKeptBelow is reply when fewer than limit answers are kept, and false
// without sending otherwise; a limit of 0 means none. The check and the
// keeping happen under one lock, so callers at once cannot pass the limit
// together.
func (a *Agent) replyKeptBelow(m proto.GuestControl, limit int) bool {
	frame, err := proto.MarshalFrame(m)
	if err != nil {
		a.logf("control channel: cannot encode %s, dropped: %v", m.Type(), err)
		if _, ok := m.(proto.Manifest); ok {
			a.reply(proto.Status{State: StateManifestFailed})
		}
		return true
	}
	a.replyMu.Lock()
	defer a.replyMu.Unlock()
	a.answersMu.Lock()
	if limit > 0 && len(a.answers) >= limit {
		a.answersMu.Unlock()
		return false
	}
	a.answerCount++
	number := a.answerCount
	a.answers = append(a.answers, heldAnswer{number: number, kind: m.Type(), frame: frame})
	for len(a.answers) > HeldLimit {
		a.logf("control channel: dropped the kept %s: more than %d answers wait", a.answers[0].kind, HeldLimit)
		a.answers = a.answers[1:]
	}
	a.answersMu.Unlock()

	if a.control == nil {
		return true
	}
	if err := a.control.write(frame); err != nil {
		a.logf("control channel: cannot send %s, kept for the next connection: %v", m.Type(), err)
		_ = a.control.c.Close()
		a.control = nil
		return true
	}
	a.markSent(number, a.control)
	return true
}

// dispatch hands a message to the worker. Poweroff does not wait in line: it
// stops what runs. False when the queue is full; the connection then closes.
func (a *Agent) dispatch(m proto.HostControl) bool {
	if _, ok := m.(proto.Poweroff); ok {
		a.requestPoweroff()
		return true
	}
	// An access answer does not wait in line behind a long job: the agent's
	// aviary-request waits for it.
	if ans, ok := m.(proto.AccessAnswer); ok {
		a.answerAccess(ans)
		return true
	}
	// Nor does an SSH agent reply: a client of the agent socket waits for it. In a
	// VM with no run there is no request, and the reply is dropped.
	if reply, ok := m.(proto.SSHAgentReply); ok {
		if a.cfg.Run != nil {
			a.cfg.Run.SSHAgentReply(reply)
		}
		return true
	}
	// Nor do the container messages: they only start, stop or hand off.
	if a.containerMessage(m) {
		return true
	}
	a.mu.Lock()
	off := a.poweringOff
	a.mu.Unlock()
	if off {
		a.logf("ignored %s: the guest is powering off", m.Type())
		return true
	}
	select {
	case a.jobs <- m:
		return true
	default:
		a.logf("control channel: more than %d messages wait; connection closed", QueueLimit)
		return false
	}
}

// requestPoweroff stops the running step, drops what waits and lets the
// worker power off.
//
// What poweroff does to work in progress. A host that stops
// a build mid-step sends poweroff, so the step's process
// group is killed and its stepResult (exit -1) still sent. Messages that
// have not started are dropped. A host that needs cleanImage done waits for
// its answer before it sends poweroff.
func (a *Agent) requestPoweroff() {
	a.mu.Lock()
	if a.poweringOff {
		a.mu.Unlock()
		return
	}
	a.poweringOff = true
	a.mu.Unlock()
	a.logf("powering off")
	a.buildCancel()
	if a.cfg.Run != nil {
		a.cfg.Run.Stop()
	}
	select {
	case a.power <- struct{}{}:
	default:
	}
}

func (a *Agent) isPoweringOff() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.poweringOff
}

// work runs the host's messages one at a time, in the order they came.
func (a *Agent) work(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-a.power:
			a.dropQueued()
			a.stopContainers()
			if err := a.cfg.Poweroff(ctx); err != nil {
				a.logf("poweroff failed: %v", err)
			}
			return
		case m := <-a.jobs:
			if a.isPoweringOff() {
				a.logf("dropped %s: the guest is powering off", m.Type())
				continue
			}
			a.run(m)
		}
	}
}

// dropQueued empties the queue without running what is in it.
func (a *Agent) dropQueued() {
	for {
		select {
		case m := <-a.jobs:
			a.logf("dropped %s: the guest is powering off", m.Type())
		default:
			return
		}
	}
}

// vmKind is what a VM has become: its first configure message decides.
type vmKind int

const (
	kindNone vmKind = iota
	kindBuild
	kindRun
	// kindSession is an image session: the
	// share and a root shell, no agent. It takes cleanImage and
	// collectManifest, and no other build message.
	kindSession
)

func (a *Agent) currentKind() vmKind {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.kind
}

// enter makes the VM a build VM, a run VM or a session VM. False when it is
// another kind. A run VM and a session VM are configured once: a second
// enter(kindRun) or enter(kindSession) is false.
//
// A second configureBuild replaces the first (it always did);
// a second configureRun is refused, since a run VM has one agent per boot.
func (a *Agent) enter(k vmKind) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	switch {
	case a.kind == kindNone:
		a.kind = k
		return true
	case a.kind == kindBuild && k == kindBuild:
		return true
	}
	return false
}

// refuse answers a message the VM's kind or state does not allow.
func (a *Agent) refuse(m proto.HostControl, why string) {
	a.logf("refused %s: %s", m.Type(), why)
	a.reply(proto.Status{State: StateRefused})
}

// allowBuild makes the VM a build VM and says so, or is false with the
// refusal sent when it is a run VM. A build message may come before
// configureBuild: a step without one runs with the base environment, and the
// VM is a build VM from then on.
func (a *Agent) allowBuild(m proto.HostControl) bool {
	if !a.enter(kindBuild) {
		a.refuse(m, "this is a run VM")
		return false
	}
	return true
}

func (a *Agent) run(m proto.HostControl) {
	ctx := a.buildCtx
	switch m := m.(type) {
	case proto.ConfigureRun:
		a.configureRun(ctx, m)
		return
	case proto.ConfigureSession:
		a.configureSession(ctx, m)
		return
	case proto.StartAgent:
		a.startAgent(m)
		return
	case proto.Signal:
		a.signalAgent(m)
		return
	case proto.Flush:
		a.flush(m)
		return
	case proto.RestoreState:
		a.restoreState(ctx, m)
		return
	case proto.CollectState:
		a.collectState(ctx, m)
		return
	case proto.ContextList, proto.ContextRead:
		a.contextRequest(m)
		return
	}
	// A session VM takes the two build messages of its seal; every other
	// build message is refused below, as on a run VM. The kind never changes
	// once it is set, so this check and allowBuild cannot disagree.
	if a.currentKind() == kindSession {
		switch m := m.(type) {
		case proto.CleanImage:
			a.cleanSession(ctx, m)
			return
		case proto.CollectManifest:
			a.collectManifest(ctx)
			return
		}
	}
	if !a.allowBuild(m) {
		return
	}
	switch m := m.(type) {
	case proto.ConfigureBuild:
		a.configureBuild(ctx, m)
	case proto.ProvisionStep:
		a.provisionStep(ctx, m)
	case proto.CollectManifest:
		a.collectManifest(ctx)
	case proto.CleanImage:
		if err := a.cfg.Clean(ctx, m.ProjectPath); err != nil {
			a.logf("cleanImage failed: %v", err)
			a.reply(proto.Status{State: StateCleanFailed})
			return
		}
		a.logf("image cleaned")
		a.reply(proto.Status{State: StateCleaned})
	default:
		// proto decodes no other host message.
		a.logf("ignored %s", m.Type())
	}
}

// collectManifest answers collectManifest on a build VM or a session VM.
func (a *Agent) collectManifest(ctx context.Context) {
	man, err := a.cfg.Manifest(ctx)
	if err != nil {
		a.logf("collectManifest failed: %v", err)
		a.reply(proto.Status{State: StateManifestFailed})
		return
	}
	// A manifest beyond the protocol's limits fails at once. The
	// limits keep every valid manifest within one frame.
	if err := man.Validate(); err != nil {
		a.logf("collectManifest failed: the manifest of %d packages and %d setuid or setgid files "+
			"is beyond the guest protocol's limits (at most %d packages, %d setuid or setgid files): %v",
			len(man.Packages), len(man.SetuidFiles), proto.Packages, proto.SetuidFiles, err)
		a.reply(proto.Status{State: StateManifestFailed})
		return
	}
	a.logf("manifest: %d packages, %d setuid or setgid files", len(man.Packages), len(man.SetuidFiles))
	a.reply(man)
}

// configureSession makes the VM an image session:
// the share at the project's path, the build CA when one is given,
// and the shell port with a root shell. It answers ready, or status
// configureFailed. A session VM takes one configureSession, as a run VM
// takes one configureRun.
func (a *Agent) configureSession(ctx context.Context, m proto.ConfigureSession) {
	if a.cfg.Run == nil {
		a.refuse(m, "this guest has no session support")
		return
	}
	if !a.enter(kindSession) {
		a.refuse(m, "a configure or build message was received before")
		return
	}
	if err := a.cfg.Run.ConfigureSession(m); err != nil {
		a.logf("configureSession failed: %v", err)
		a.reply(proto.Status{State: StateConfigureFailed})
		return
	}
	if m.CACertificate != "" {
		if err := a.cfg.InstallCA(ctx, m.CACertificate); err != nil {
			a.logf("configureSession failed: install the CA: %v", err)
			a.reply(proto.Status{State: StateConfigureFailed})
			return
		}
	}
	a.logf("configured image session at %s", m.MountPath)
	a.reply(proto.Ready{})
}

// cleanSession is cleanImage on a session VM: it ends the
// shells, unmounts the project copy and removes its mount point, runs Clean,
// which fails when the project path is still in the image, then the session
// check. It answers sessionCleaned, or status cleanFailed. The project path
// must be the session's mount path: Clean then checks the path that held the
// copy.
func (a *Agent) cleanSession(ctx context.Context, m proto.CleanImage) {
	failed := func(format string, args ...any) {
		a.logf("cleanImage failed: "+format, args...)
		a.reply(proto.Status{State: StateCleanFailed})
	}
	mountPath := a.cfg.Run.SessionMountPath()
	switch {
	case mountPath == "":
		failed("the image session is not configured")
		return
	case m.ProjectPath != mountPath:
		// A different path would let Clean check a path that
		// never held the copy, so it is refused.
		failed("the project path %q is not the session's mount path %q", m.ProjectPath, mountPath)
		return
	}
	if err := a.cfg.Run.EndSession(); err != nil {
		failed("%v", err)
		return
	}
	if err := a.cfg.Clean(ctx, mountPath); err != nil {
		failed("%v", err)
		return
	}
	found, err := a.cfg.SessionCheck(ctx)
	if err != nil {
		failed("session check: %v", err)
		return
	}
	answer := sessionAnswer(found)
	if err := answer.Validate(); err != nil {
		// A path the protocol cannot carry: never seal on what was not shown.
		failed("session check: %v", err)
		return
	}
	a.logf("image session cleaned: %d credential files found, privilege fault %q",
		len(answer.FoundFiles), answer.PrivilegeFault)
	a.reply(answer)
}

// sessionAnswer is the session check as the answer. More than
// proto.SessionFoundFiles paths are cut to that many: the list still is not
// empty, so the host still asks. A fault longer than the protocol allows is
// cut at a character boundary; it is never empty, so it still refuses.
func sessionAnswer(found clean.SessionFindings) proto.SessionCleaned {
	files := found.FoundFiles
	if len(files) > proto.SessionFoundFiles {
		files = files[:proto.SessionFoundFiles]
	}
	fault := found.PrivilegeFault
	for len(fault) > proto.PrivilegeFaultBytes {
		_, size := utf8.DecodeLastRuneInString(fault)
		fault = fault[:len(fault)-size]
	}
	return proto.SessionCleaned{FoundFiles: append([]string{}, files...), PrivilegeFault: fault}
}

// configureBuild keeps the build's environment for every later step and
// installs the build's CA.
//
// ConfigureBuild is the first message to a build VM, but a
// step that comes without one runs with the base environment, and a second
// configureBuild replaces the first.
func (a *Agent) configureBuild(ctx context.Context, m proto.ConfigureBuild) {
	a.mu.Lock()
	a.env = maps.Clone(m.Environment)
	a.mu.Unlock()
	if err := a.cfg.InstallCA(ctx, m.CACertificate); err != nil {
		a.logf("configureBuild %s failed: %v", m.BuildID, err)
		a.reply(proto.Status{State: StateConfigureFailed})
		return
	}
	if a.cfg.WaitNetwork != nil {
		start := time.Now()
		if err := a.cfg.WaitNetwork(ctx); err != nil {
			a.logf("configureBuild %s: the network is not up: %v", m.BuildID, err)
		} else {
			a.logf("network up after %s", time.Since(start).Round(time.Millisecond))
		}
	}
	a.logf("configured build %s", m.BuildID)
	a.reply(proto.Ready{})
}

// provisionStep runs one step. Its output goes to the events channel while
// it runs, all of it before the stepResult on the control channel. The two
// channels have no order between them, so the stepResult names the sequence
// number of the step's last event, and the host waits for the events up to it.
//
// The outbox drops its oldest events beyond its limit but always keeps the
// newest one until the host acknowledges it. So the event the stepResult
// names always reaches the host; events dropped before it show there as a
// gap in the sequence numbers, which the host logs, and never make the host
// wait.
func (a *Agent) provisionStep(ctx context.Context, m proto.ProvisionStep) {
	a.mu.Lock()
	env := maps.Clone(a.env)
	a.mu.Unlock()
	a.logf("step %d (%s) started", m.Index, m.Name)
	// Calls of the output function never overlap, and Run returns after the
	// last one, so last needs no lock.
	var last int64
	res := a.steps.Run(ctx, m, env, func(stream proto.Stream, data []byte) {
		// A failed write detaches the connection; the event stays in the
		// outbox and goes out again on the next one, so it still counts.
		if sequence, _ := a.outbox.Send(proto.StepOutput{Index: m.Index, Stream: stream, Data: data}); sequence > 0 {
			last = sequence
		}
	})
	a.logf("step %d (%s) ended with %d after %d ms", m.Index, m.Name, res.ExitCode, res.Duration.Milliseconds())
	a.reply(res.StepResult(m.Index, last))
}

// configureRun sets up the run: the share, the project path, the VM-local
// folders, the CA when one is given and the agent's home files. It answers
// ready, or status configureFailed with the reason on the console. A run VM
// takes one configureRun, whether it worked or not; the guest stays up for
// poweroff either way.
func (a *Agent) configureRun(ctx context.Context, m proto.ConfigureRun) {
	if a.cfg.Run == nil {
		a.refuse(m, "this guest has no run support")
		return
	}
	if !a.enter(kindRun) {
		a.refuse(m, "a configure message was received before")
		return
	}
	if a.cfg.RosettaFault != nil {
		a.logf("configureRun %s failed: Rosetta: %v", m.RunID, a.cfg.RosettaFault)
		a.reply(proto.Status{State: StateRosettaFailed})
		return
	}
	if err := a.cfg.Run.Configure(m); err != nil {
		a.logf("configureRun %s failed: %v", m.RunID, err)
		state := StateConfigureFailed
		if errors.Is(err, agentform.ErrForm) {
			state = StateAgentFormFailed
		}
		a.reply(proto.Status{State: state})
		return
	}
	a.mu.Lock()
	a.runUID = int(m.GuestUser.UID)
	a.runGID, a.runMount = int(m.GuestUser.GID), m.MountPath
	a.mu.Unlock()
	if m.CACertificate != "" {
		if err := a.cfg.InstallCA(ctx, m.CACertificate); err != nil {
			a.logf("configureRun %s failed: install the CA: %v", m.RunID, err)
			a.reply(proto.Status{State: StateConfigureFailed})
			return
		}
	}
	a.logf("configured run %s", m.RunID)
	a.reply(proto.Ready{})
}

// startAgent starts the agent; it returns when the agent runs. Its end comes
// later as agentExited.
func (a *Agent) startAgent(m proto.StartAgent) {
	if a.cfg.Run == nil || a.currentKind() != kindRun {
		a.refuse(m, "this is not a run VM")
		return
	}
	if err := a.cfg.Run.Start(m); err != nil {
		a.logf("startAgent failed: %v", err)
		state := StateStartFailed
		if errors.Is(err, run.ErrRefused) {
			state = StateRefused
		}
		a.reply(proto.Status{State: state})
		return
	}
	a.startContainers()
}

// signalAgent signals the agent's process group. The signal of the
// control channel may be KILL.
func (a *Agent) signalAgent(m proto.Signal) {
	if a.cfg.Run == nil || a.currentKind() != kindRun {
		a.refuse(m, "this is not a run VM")
		return
	}
	if err := a.cfg.Run.Signal(m.Name); err != nil {
		a.logf("signal %s: %v", m.Name, err)
	}
}

// contextRequest answers contextList and contextRead. It
// never refuses and never changes the VM's kind: a VM that is not a
// configured run VM answers notFound, and the runner answers every other
// outcome with a status. The read runs on its own, so it does not hold the
// queue of host messages.
func (a *Agent) contextRequest(m proto.HostControl) {
	if a.cfg.Run == nil || a.currentKind() != kindRun {
		a.reply(run.ContextAnswer(m, proto.ContextStatusNotFound))
		return
	}
	a.cfg.Run.Context(m, a.reply)
}

// flush freezes the run's processes and syncs the share before the host takes
// a checkpoint, then answers flushed.
func (a *Agent) flush(m proto.Flush) {
	if a.cfg.Run == nil || a.currentKind() != kindRun {
		a.refuse(m, "this is not a run VM")
		return
	}
	answer, err := a.cfg.Run.Flush(m)
	if err != nil {
		a.refuse(m, err.Error())
		return
	}
	a.reply(answer)
}

// The containers of a live run (guest protocol
// 10). The watcher starts when the agent starts and stops for good when the
// agent exits, on poweroff and when Serve ends; no goroutine of it is left.
// The guest sends container frames only after the host asked with
// containerWatch or containerLogWatch, which a host of protocol 9 or older
// never sends, so such a host gets none.
//
// Container frames are answers like the others (the host numbers every
// answer), so they are kept until a host message shows the host read
// them. A frame is offered only while fewer than ContainerHeldMax answers are
// kept; otherwise the watcher waits. So a flood of log chunks can never push
// agentExited or another answer out of the HeldLimit kept answers: at most
// ContainerHeldMax-1 kept, plus one frame from each of the watcher's
// goroutines (one list, run.ContainerLogWatches logs), stays below HeldLimit.
// Since the check and the keeping are one step (replyKeptBelow), container
// frames never make more than ContainerHeldMax kept answers.
// The host confirms by sending any message; a host that watches sends
// containerWatch on again, which changes nothing else, to confirm.

// ContainerHeldMax is the number of kept answers at which container frames
// wait.
const ContainerHeldMax = 8

// ContainerActions is the most container actions run at once; a further one
// is dropped with a line on the console. 4.
const ContainerActions = 4

// Containers is what the agent needs of run.ContainerWatcher.
type Containers interface {
	Watch(on bool)
	WatchLog(m proto.ContainerLogWatch) error
	Act(ctx context.Context, m proto.ContainerAction) error
	Close()
}

// startContainers makes the watcher of the run that just started. It does
// nothing after the run ended or once the agent closes.
func (a *Agent) startContainers() {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.containers != nil || a.containersEnded || a.closing {
		return
	}
	newWatcher := a.cfg.NewContainers
	if newWatcher == nil {
		newWatcher = func(uid int, send func(proto.GuestControl) bool) Containers {
			return run.NewContainerWatcher(run.ContainerConfig{UID: uid, Send: send, Log: a.logf})
		}
	}
	a.containersMu.Lock()
	a.containersLive = true
	a.containersMu.Unlock()
	a.containers = newWatcher(a.runUID, a.sendContainerFrame)
	a.containersCtx, a.containersCancel = context.WithCancel(context.Background())
}

// stopContainers stops the watcher for good and waits for its goroutines and
// for the actions under way.
func (a *Agent) stopContainers() {
	a.containersMu.Lock()
	a.containersLive = false
	a.containersMu.Unlock()
	a.mu.Lock()
	c, cancel := a.containers, a.containersCancel
	a.containers, a.containersCancel = nil, nil
	a.containersEnded = true
	a.mu.Unlock()
	if c == nil {
		return
	}
	cancel()
	a.containerActs.Wait()
	c.Close()
}

// sendContainerFrame is the watcher's Send: false while ContainerHeldMax
// answers are kept or once the run ended.
func (a *Agent) sendContainerFrame(m proto.GuestControl) bool {
	a.containersMu.RLock()
	defer a.containersMu.RUnlock()
	if !a.containersLive {
		return false
	}
	return a.replyKeptBelow(m, ContainerHeldMax)
}

// containerMessage handles containerWatch, containerLogWatch and
// containerAction; false for any other message. Without a live run it logs
// and drops them. An action runs on its own goroutine, so a slow Podman never
// holds the control channel; its result shows in the next list. The watcher
// acts only on an id of the last list it sent.
func (a *Agent) containerMessage(m proto.HostControl) bool {
	switch m.(type) {
	case proto.ContainerWatch, proto.ContainerLogWatch, proto.ContainerAction:
	default:
		return false
	}
	a.mu.Lock()
	c, ctx := a.containers, a.containersCtx
	if c == nil {
		a.mu.Unlock()
		// a run VM serves one run per boot, so once its agent
		// exited the containers stay off until the next boot.
		a.logf("ignored %s: no run is live", m.Type())
		return true
	}
	switch m := m.(type) {
	case proto.ContainerWatch:
		a.mu.Unlock()
		c.Watch(m.On)
	case proto.ContainerLogWatch:
		a.mu.Unlock()
		if err := c.WatchLog(m); err != nil {
			a.logf("containerLogWatch %s: %v", m.ID, err)
		}
	case proto.ContainerAction:
		if a.containerActing >= ContainerActions {
			a.mu.Unlock()
			a.logf("dropped containerAction %s %s: %d actions are under way", m.Action, m.ID, ContainerActions)
			return true
		}
		a.containerActing++
		a.containerActs.Add(1)
		a.mu.Unlock()
		go func() {
			defer a.containerActs.Done()
			if err := c.Act(ctx, m); err != nil {
				a.logf("containerAction %s %s: %v", m.Action, m.ID, err)
			}
			a.mu.Lock()
			a.containerActing--
			a.mu.Unlock()
		}()
	}
	return true
}
