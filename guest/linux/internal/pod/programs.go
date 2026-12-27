package pod

import (
	"context"
	"errors"
	"io"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/link"
)

const (
	// maxRunning is how many programs run at one time. Each has three streams, and a link allows 128.
	maxRunning = 32
	// maxStarts is how many a run can start. Every id is remembered, so that none is used twice.
	maxStarts = 1 << 16
	// maxEarly is how many signals wait for a program that is still starting.
	maxEarly = 16
)

var signals = map[string]syscall.Signal{
	"SIGHUP": syscall.SIGHUP, "SIGINT": syscall.SIGINT, "SIGQUIT": syscall.SIGQUIT, "SIGTERM": syscall.SIGTERM,
	"SIGKILL": syscall.SIGKILL, "SIGUSR1": syscall.SIGUSR1, "SIGUSR2": syscall.SIGUSR2,
}

// Output is the end of an output that the guest reads.
type Output interface {
	io.ReadCloser
	SetReadDeadline(t time.Time) error
}

// program is one start, from the message to the end of its streams.
type program struct {
	mu    sync.Mutex
	proc  Process          // nil until it runs
	early []syscall.Signal // came before it ran
	size  *link.Size       // came before it ran
}

func (p *program) signal(sig syscall.Signal) {
	p.mu.Lock()
	defer p.mu.Unlock()
	switch {
	case p.proc != nil:
		_ = p.proc.Signal(sig) // one that is over is no error
	case len(p.early) < maxEarly:
		p.early = append(p.early, sig)
	}
}

func (p *program) resize(s link.Size) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.proc == nil {
		p.size = &s
		return
	}
	_ = p.proc.Resize(s)
}

func (p *program) runs(proc Process) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.proc = proc
	if p.size != nil {
		_ = proc.Resize(*p.size)
	}
	for _, sig := range p.early {
		_ = proc.Signal(sig)
	}
	p.early = nil
}

// streams are those of one program.
type streams struct{ in, out, err *link.Stream }

func (s streams) reset() {
	for _, one := range []*link.Stream{s.in, s.out, s.err} {
		if one != nil {
			one.Reset(0)
		}
	}
}

func openStreams(ctx context.Context, l *link.Link, m link.Start) (s streams, err error) {
	defer func() {
		if err != nil {
			s.reset()
		}
	}()
	if s.out, err = l.OpenChannel(ctx, link.OutputChannel, m.ID); err != nil {
		return s, err
	}
	if m.Terminal == nil {
		if s.err, err = l.OpenChannel(ctx, link.ErrorChannel, m.ID); err != nil {
			return s, err
		}
	}
	if m.Input {
		s.in, err = l.OpenChannel(ctx, link.InputChannel, m.ID)
	}
	return s, err
}

// lateOutput is how long an output may stay silent after its program ended before it is closed. A process
// that the program left behind can hold it open for ever.
const lateOutput = 2 * time.Second

// A process that is left behind can also write for ever. So an output ends when the guest has waited for it this
// long after the program ended, or has read this much since. Time in which the link takes nothing does not count:
// what the program itself wrote is in the pipe by then and must all arrive. The number of bytes is far above the
// largest pipe that a program without rights can have, which is 1 MiB. Tests shorten both.
var (
	allOutput = 30 * time.Second
	allBytes  = 64 << 20
)

// serve moves the bytes of a program and returns when it is over and its output was handed to the link.
// broken is called when the keeper sends where it only receives.
func serve(proc Process, s streams, exited func(status, signal int), broken func()) {
	out, errOut := proc.Outputs()
	var over atomic.Bool // the program ended
	var wg sync.WaitGroup
	pump := func(from Output, to *link.Stream) {
		defer wg.Done()
		sendOutput(from, to, &over)
	}
	wg.Add(1)
	go pump(out, s.out)
	go onlyReceives(s.out, broken)
	if errOut != nil {
		wg.Add(1)
		go pump(errOut, s.err)
		go onlyReceives(s.err, broken)
	}
	if s.in != nil {
		go func() {
			_, _ = io.Copy(proc.Input(), s.in)
			_ = proc.Input().Close()
			_ = s.in.Close()
		}()
	}
	status, signal := proc.Wait()
	over.Store(true)
	late := time.Now().Add(lateOutput) // for a read that waits already
	_ = out.SetReadDeadline(late)
	if errOut != nil {
		_ = errOut.SetReadDeadline(late)
	}
	if s.in != nil {
		_ = proc.Input().Close()
		_ = s.in.Close()
	}
	exited(status, signal)
	wg.Wait()
}

func sendOutput(from Output, to *link.Stream, over *atomic.Bool) {
	defer func() { _ = from.Close() }()
	buf := make([]byte, 32<<10)
	lost := false
	left, bytes := allOutput, allBytes // from the end of the program on
	for left > 0 && bytes > 0 {
		ended := over.Load()
		begin := time.Now()
		if ended {
			_ = from.SetReadDeadline(begin.Add(min(lateOutput, left)))
		}
		n, err := from.Read(buf)
		if ended {
			left -= time.Since(begin)
			bytes -= n
		}
		if n > 0 && !lost {
			// Without a reader the output is thrown away, so that the program goes on.
			_, werr := to.Write(buf[:n])
			lost = werr != nil
		}
		if !ended && errors.Is(err, os.ErrDeadlineExceeded) {
			continue // the program ended just before this read, which says nothing about what is in the pipe
		}
		// Every other error is the end: also EIO, which a terminal gives when nobody holds its other side, and
		// a deadline once the program is over.
		if err != nil {
			break
		}
	}
	_ = to.CloseWrite()
}

// onlyReceives waits for the end of the peer's direction of a stream on which the peer sends nothing.
func onlyReceives(s *link.Stream, broken func()) {
	var b [1]byte
	if n, _ := s.Read(b[:]); n > 0 {
		broken()
	}
}
