package pod

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/podfiles"
)

// StateFolder is where the guest keeps the base. It makes the folder, for itself alone.
const StateFolder = "/run/aviary/state"

// helperTime is how long the process for files has to take back what it did, once nobody waits for it.
const helperTime = 5 * time.Second

// maxTransfers is how many requests about files run at one time.
const maxTransfers = 4

// files does the one request of a files stream. All that touches the program's tree is done by a process with
// the rights of the program (podfiles.Serve). This process only passes messages on, each read strictly, and
// keeps the base.
func (s *session) files(stream *link.Stream) {
	defer func() { _ = stream.Close() }()
	m, err := link.ReadMessage(stream, link.FilesChannel, link.KeeperSide)
	if err != nil {
		if errors.Is(err, link.ErrChannel) {
			s.fault("a request about files")
		}
		return
	}
	if m, is := m.(link.Live); is {
		if err := s.liveFolder(m, stream); err != nil {
			s.guest.cfg.Logf("the live folder: %v", err)
			stream.Reset(resetBroken)
			return
		}
		_ = stream.CloseWrite()
		return
	}
	last, err := s.transfer(m, stream)
	switch {
	case errors.Is(err, errFilesRule):
		s.fault("a request about files")
	case err != nil:
		_ = link.WriteMessage(stream, podfiles.Failure(err))
	case last != nil:
		_ = link.WriteMessage(stream, last)
	}
	_ = stream.CloseWrite()
}

// errFilesRule says that the keeper sent something that is no request.
var errFilesRule = errors.New("no request")

func refusal(text string) error { return &podfiles.Error{Code: link.FailedRefused, Text: text} }

// transfer does the request and gives the message that ends the answer, if it was not sent yet. It is sent when
// all is over here: the keeper may start a program as soon as it has it.
func (s *session) transfer(m link.Message, stream *link.Stream) (last link.Message, err error) {
	g := s.guest
	switch m.(type) {
	case link.Clone, link.Base, link.Put:
		_, put := m.(link.Put)
		done, err := g.enter(!put) // the other two only before the first program
		if err != nil {
			return nil, err
		}
		defer done()
	case link.Get, link.Result:
		// What is left of a run can be fetched, once nothing of the program changes it any more.
		if err := g.leftOver(s.ctx); err != nil {
			return nil, err
		}
	default:
		return nil, errFilesRule
	}
	select {
	case g.transfers <- struct{}{}:
		defer func() { <-g.transfers }()
	default:
		return nil, refusal("too many transfers at one time")
	}
	if _, is := m.(link.Get); !is {
		g.moving.Lock()
		defer g.moving.Unlock()
	}
	switch m := m.(type) {
	case link.Base:
		return s.keepBase(m, stream)
	case link.Result:
		return nil, s.result(m, stream)
	}
	return s.pass(m, stream)
}

// resetBroken is the code with which a live folder that broke off ends its stream.
const resetBroken = 2

// liveFolder carries the bytes between the stream and the process that serves the folder. That process has the rights of the
// program, and the other end believes nothing of it. nil: it came to its end.
func (s *session) liveFolder(m link.Live, stream *link.Stream) error {
	g := s.guest
	if m.Phase == link.LiveLast {
		if err := g.leftOver(s.ctx); err != nil {
			return err
		}
	} else {
		done, err := g.enter(m.Phase == link.LiveFirst)
		if err != nil {
			return err
		}
		defer done()
	}
	select {
	case g.transfers <- struct{}{}:
		defer func() { <-g.transfers }()
	default:
		return refusal("too many transfers at one time")
	}
	h, _, done, err := s.begin(m, stream)
	if err != nil {
		return err
	}
	defer done()
	go func() {
		_, _ = io.Copy(h.Input(), stream)
		_ = h.Input().Close()
	}()
	if _, err := io.Copy(stream, h.out); err != nil {
		return err
	}
	<-h.gone
	if h.status != 0 {
		return fmt.Errorf("the process ended with %d", h.status)
	}
	return nil
}

// enter lets something write into the program's tree, and says when it has ended.
func (g *Guest) enter(first bool) (done func(), err error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	switch {
	case !g.built || g.ended:
		return nil, refusal("there is no machine to put files into")
	case g.stopping:
		return nil, refusal("the run is ending")
	case first && g.started:
		return nil, refusal("a program was started already")
	case !first:
		return func() {}, nil
	}
	g.filling++
	return func() {
		g.mu.Lock()
		defer g.mu.Unlock()
		g.filling--
	}, nil
}

// leftOver waits while the run is ending.
func (g *Guest) leftOver(ctx context.Context) error {
	g.mu.Lock()
	built, stopping := g.built, g.stopping
	g.mu.Unlock()
	if !built {
		return refusal("there is no machine to take files from")
	}
	if stopping {
		select {
		case <-g.over:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

// forFiles is the id of a process that does a request about files. No program of a keeper has it.
const forFiles = "files"

// helper is the process that does one request.
type helper struct {
	Process
	out  *bufio.Reader
	gone chan struct{} // closed when it was waited for
	// status is the exit status, once gone is closed.
	status int
}

// helper starts the process that does one request, and gives it the request. It is waited for from the start: a
// process that ended and was not waited for would look, to a stop, like one that does not want to end.
func (s *session) helper(m link.Message) (*helper, error) {
	g := s.guest
	g.mu.Lock()
	ctx, argv := g.halt, g.cfg.Files
	if g.stopping {
		select {
		case <-g.over:
			ctx = s.ctx
		default:
			g.mu.Unlock()
			return nil, refusal("the run is ending")
		}
	} else {
		// A stop waits until this process is there to be ended.
		g.starts.Add(1)
		defer g.starts.Done()
		argv = append(slices.Clone(argv), FilesLive)
	}
	g.mu.Unlock()
	proc, err := g.cfg.Machine.Start(ctx, link.Start{ID: forFiles, Argv: argv, Dir: "/", Env: []string{}, Input: true})
	if err != nil {
		return nil, fmt.Errorf("the process for files: %w", err)
	}
	out, errOut := proc.Outputs()
	h := &helper{Process: proc, out: bufio.NewReaderSize(out, 64<<10), gone: make(chan struct{})}
	go func() {
		status, signal := proc.Wait()
		if h.status = status; signal != 0 {
			h.status = 128 + signal
		}
		close(h.gone)
	}()
	go func() { _, _ = io.Copy(io.Discard, errOut) }()
	// A process that ends at once shows in what it does not answer.
	_ = link.WriteMessage(proc.Input(), m)
	return h, nil
}

func (h *helper) finish() {
	_ = h.Signal(syscall.SIGKILL)
	<-h.gone
	out, errOut := h.Outputs()
	_ = h.Input().Close()
	_ = out.Close()
	_ = errOut.Close()
}

// giveUp lets the process take back what it did, by the end of its input. The program can have stopped it, since
// both have one user, so it does not get for ever.
func (h *helper) giveUp() {
	_ = h.Input().Close()
	select {
	case <-h.gone:
	case <-time.After(helperTime):
		_ = h.Signal(syscall.SIGKILL)
	}
}

// waitedFor gives a context that ends when the keeper gives the request up or the link ends.
func (s *session) waitedFor(stream *link.Stream) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(s.ctx)
	go func() {
		look := time.NewTicker(200 * time.Millisecond)
		defer look.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-look.C:
				// A write of nothing tells whether the stream still stands. A read does not, after its end.
				if _, err := stream.Write(nil); err != nil {
					cancel()
					return
				}
			}
		}
	}()
	return ctx, cancel
}

// begin starts the process for m. It ends when nobody waits for the request any more. The caller calls done.
func (s *session) begin(m link.Message, stream *link.Stream) (h *helper, ctx context.Context, done func(), err error) {
	if h, err = s.helper(m); err != nil {
		return nil, nil, nil, err
	}
	ctx, cancel := s.waitedFor(stream)
	stop := context.AfterFunc(ctx, h.giveUp)
	return h, ctx, func() { stop(); cancel(); h.finish() }, nil
}

// pass lets the helper do m, and hands its answer on. Only whole messages that a guest may send get through, so
// a helper that is ended in the middle still leaves room for the message that says so.
func (s *session) pass(m link.Message, stream *link.Stream) (link.Message, error) {
	h, _, done, err := s.begin(m, stream)
	if err != nil {
		return nil, err
	}
	defer done()
	if _, is := m.(link.Put); is {
		go func() {
			_, _ = io.Copy(h.Input(), stream)
			_ = h.Input().Close() // also when the keeper gave up
		}()
	} else {
		go s.nothingMore(stream)
	}
	for {
		answer, err := link.ReadMessage(h.out, link.FilesChannel, link.GuestSide)
		if err != nil {
			return nil, &podfiles.Error{Code: link.FailedOther, Text: "the transfer was ended"}
		}
		switch answer := answer.(type) {
		case link.Cloned:
			if len(answer.Commit) == 64 {
				s.guest.sha256 = path.Clean(m.(link.Clone).Path)
			}
			return answer, nil
		case link.Done, link.Failed, link.End:
			return answer, nil
		}
		if err := link.WriteMessage(stream, answer); err != nil {
			return nil, err // the keeper gave up
		}
	}
}

// nothingMore ends the link when the keeper sends more than a request.
func (s *session) nothingMore(stream *link.Stream) {
	var b [1]byte
	if n, _ := stream.Read(b[:]); n > 0 {
		s.fault("bytes after a request about files")
	}
}

func (s *session) keepBase(m link.Base, stream *link.Stream) (link.Message, error) {
	g := s.guest
	if g.base != nil {
		return nil, refusal("there is a base already")
	}
	if err := ownFolder(g.cfg.State); err != nil {
		return nil, err
	}
	h, _, done, err := s.begin(link.Get{Path: m.Path, WithoutGit: true}, stream)
	if err != nil {
		return nil, err
	}
	defer done()
	go s.nothingMore(stream)
	if g.base, err = podfiles.NewBase(m.Path, g.cfg.State, h.out); err != nil {
		return nil, err
	}
	g.base.SHA256 = g.sha256 != "" && strings.HasPrefix(path.Clean(m.Path)+"/", g.sha256+"/")
	return link.Done{}, nil
}

func (s *session) result(m link.Result, stream *link.Stream) error {
	base := s.guest.base
	if base == nil {
		return refusal("there is no base")
	}
	h, ctx, done, err := s.begin(link.Get{Path: base.Path, WithoutGit: true}, stream)
	if err != nil {
		return err
	}
	defer done()
	go s.nothingMore(stream)
	return base.Result(ctx, m, h.out, stream)
}

// ownFolder makes a folder that only this user may enter, and refuses one that is there and is not so.
func ownFolder(path string) error {
	if err := os.MkdirAll(path, 0o700); err != nil {
		return err
	}
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || !fi.IsDir() || int(st.Uid) != os.Geteuid() || fi.Mode().Perm()&0o077 != 0 {
		return errors.New("the folder of the guest program is open to others")
	}
	return nil
}
