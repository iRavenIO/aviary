package agent

import (
	"context"
	"errors"
	"io"
	"maps"
	"net"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// controlConn is one host connection on the control channel. Every write
// goes through send, so frames never interleave.
type controlConn struct {
	c  net.Conn
	mu sync.Mutex
}

func (cc *controlConn) send(m proto.Message) error {
	cc.mu.Lock()
	defer cc.mu.Unlock()
	return proto.WriteMessage(cc.c, m)
}

// serveControl runs one control connection: hello first (spec 14.3), then
// the answers held while no connection was open, then the heartbeat, while
// it reads the host's messages. Anything the host sends that proto refuses,
// run-VM messages among them, closes the connection: after a refused frame
// the stream cannot be trusted (spec 7.7).
func (a *Agent) serveControl(ctx context.Context, c net.Conn) {
	cc := &controlConn{c: c}
	if err := cc.send(a.hello()); err != nil {
		a.logf("control channel: cannot send hello: %v", err)
		return
	}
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
		if !a.dispatch(m) {
			return
		}
	}
}

// attachControl makes cc the connection for answers and sends it the held
// ones, in order.
func (a *Agent) attachControl(cc *controlConn) bool {
	a.replyMu.Lock()
	defer a.replyMu.Unlock()
	held := a.held
	a.held = nil
	for i, m := range held {
		if err := cc.send(m); err != nil {
			a.held = held[i:]
			a.logf("control channel: cannot send a held %s: %v", m.Type(), err)
			return false
		}
	}
	a.control = cc
	return true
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

// reply sends an answer on the open control connection. Without one, or when
// the write fails, the answer is held for the next connection.
func (a *Agent) reply(m proto.GuestControl) {
	a.replyMu.Lock()
	defer a.replyMu.Unlock()
	if a.control != nil {
		err := a.control.send(m)
		if err == nil {
			return
		}
		a.logf("control channel: cannot send %s, held for the next connection: %v", m.Type(), err)
		_ = a.control.c.Close()
		a.control = nil
	}
	a.held = append(a.held, m)
	if len(a.held) > HeldLimit {
		a.logf("control channel: dropped a held %s", a.held[0].Type())
		a.held = a.held[1:]
	}
}

// dispatch hands a message to the worker. Poweroff does not wait in line: it
// stops what runs. False when the queue is full; the connection then closes.
func (a *Agent) dispatch(m proto.HostControl) bool {
	if _, ok := m.(proto.Poweroff); ok {
		a.requestPoweroff()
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
// Spec is silent: what poweroff does to work in progress. A host that stops
// a build mid-step sends poweroff (spec 8.8 step 10), so the step's process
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

func (a *Agent) run(m proto.HostControl) {
	ctx := a.buildCtx
	switch m := m.(type) {
	case proto.ConfigureBuild:
		a.configureBuild(ctx, m)
	case proto.ProvisionStep:
		a.provisionStep(ctx, m)
	case proto.CollectManifest:
		man, err := a.cfg.Manifest(ctx)
		if err == nil {
			err = man.Validate()
		}
		if err != nil {
			a.logf("collectManifest failed: %v", err)
			a.reply(proto.Status{State: StateManifestFailed})
			return
		}
		a.logf("manifest: %d packages, %d setuid or setgid files", len(man.Packages), len(man.SetuidFiles))
		a.reply(man)
	case proto.CleanImage:
		if err := a.cfg.Clean(ctx, m.ProjectPath); err != nil {
			a.logf("cleanImage failed: %v", err)
			a.reply(proto.Status{State: StateCleanFailed})
			return
		}
		a.logf("image cleaned")
		a.reply(proto.Status{State: StateCleaned})
	default:
		// proto decodes no other host message in M1.
		a.logf("ignored %s", m.Type())
	}
}

// configureBuild keeps the build's environment for every later step and
// installs the build's CA (spec 14.5).
//
// Spec is silent: configureBuild is the first message to a build VM, but a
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
	a.logf("configured build %s", m.BuildID)
	a.reply(proto.Ready{})
}

// provisionStep runs one step. Its output goes to the events channel while
// it runs, all of it before the stepResult on the control channel.
func (a *Agent) provisionStep(ctx context.Context, m proto.ProvisionStep) {
	a.mu.Lock()
	env := maps.Clone(a.env)
	a.mu.Unlock()
	a.logf("step %d (%s) started", m.Index, m.Name)
	res := a.steps.Run(ctx, m, env, func(stream proto.Stream, data []byte) {
		// A failed write detaches the connection; the event stays in the
		// outbox and goes out again on the next one.
		_, _ = a.outbox.Send(proto.StepOutput{Index: m.Index, Stream: stream, Data: data})
	})
	a.logf("step %d (%s) ended with %d after %d ms", m.Index, m.Name, res.ExitCode, res.Duration.Milliseconds())
	a.reply(res.StepResult(m.Index))
}
