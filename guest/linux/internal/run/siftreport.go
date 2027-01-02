package run

import (
	"net"
	"os"
	"slices"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/siftreport"
)

// The reader of Sift's reports. The hook of the
// agent sends one datagram per sifted call to Config.SiftSocket. This reader takes a datagram
// only from the agent's user, checks it with siftreport.Parse, adds it to the sums of its rule
// and sends siftReport on the control channel at most SiftReportLimit times per
// SiftReportWindow. Reports over that rate are not lost: they stay in the sums, which go with
// the next send of their rule or when the socket closes, before the agent's exit is sent. A
// datagram is untrusted: anything the agent runs can send one, so it moves nothing but these
// numbers.

const (
	// SiftReportLimit is the most siftReport messages sent in one SiftReportWindow.
	SiftReportLimit = 50
	// SiftReportWindow is the window of SiftReportLimit.
	SiftReportWindow = time.Second
)

// siftReports is the open socket of one agent.
type siftReports struct {
	conn  *net.UnixConn
	path  string
	uid   int
	once  sync.Once
	done  chan struct{}
	tally *siftTally
}

// siftTally keeps the sums not yet sent and the rate of the sends. now is passed in by the
// caller, so a test sets the time.
type siftTally struct {
	mu      sync.Mutex
	limit   int
	window  time.Duration
	start   time.Time
	sent    int
	pending map[string]proto.SiftReport
}

func newSiftTally(limit int, window time.Duration) *siftTally {
	return &siftTally{limit: limit, window: window, pending: map[string]proto.SiftReport{}}
}

// addSift adds b to a, saturating at the bounds of proto.SiftReport.Validate, so the sum is
// always a valid message.
func addSift(a, b proto.SiftReport) proto.SiftReport {
	calls := min(a.Calls+b.Calls, proto.SiftCallsMax)
	in := min(a.BytesIn+b.BytesIn, calls*proto.SiftBytesMax)
	return proto.SiftReport{
		Rule:         b.Rule,
		Calls:        calls,
		BytesIn:      in,
		BytesOut:     min(a.BytesOut+b.BytesOut, in),
		LinesLeftOut: min(a.LinesLeftOut+b.LinesLeftOut, calls*proto.SiftLinesMax),
	}
}

// add adds m to the sums of its rule and returns the sum to send now, if the rate allows one.
func (t *siftTally) add(m proto.SiftReport, now time.Time) (proto.SiftReport, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.pending[m.Rule] = addSift(t.pending[m.Rule], m)
	if now.Sub(t.start) >= t.window || now.Before(t.start) {
		t.start, t.sent = now, 0
	}
	if t.sent >= t.limit {
		return proto.SiftReport{}, false
	}
	t.sent++
	sum := t.pending[m.Rule]
	delete(t.pending, m.Rule)
	return sum, true
}

// restore puts back a sum that could not be sent, so it goes with a later send. It takes no
// part of the rate: the sums stay bounded by the rule list and saturate.
func (t *siftTally) restore(m proto.SiftReport) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if old, ok := t.pending[m.Rule]; ok {
		m = addSift(old, m)
	}
	t.pending[m.Rule] = m
}

// drain returns every sum not yet sent, by rule, and forgets them.
func (t *siftTally) drain() []proto.SiftReport {
	t.mu.Lock()
	defer t.mu.Unlock()
	out := make([]proto.SiftReport, 0, len(t.pending))
	for _, m := range t.pending {
		out = append(out, m)
	}
	slices.SortFunc(out, func(a, b proto.SiftReport) int {
		switch {
		case a.Rule < b.Rule:
			return -1
		case a.Rule > b.Rule:
			return 1
		}
		return 0
	})
	clear(t.pending)
	return out
}

// OnSift sets the function that sends siftReport on the control channel. It returns false
// when the channel is busy or down; the sum then stays in the tally.
func (r *Runner) OnSift(f func(proto.SiftReport) bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.onSift = f
}

// openSiftReports opens Config.SiftSocket for the agent's user and starts its reader. No
// path, or a socket that cannot be made, is logged and the run goes on without reports.
func (r *Runner) openSiftReports(uid, gid int) {
	path := r.cfg.SiftSocket
	if path == "" {
		return
	}
	conn, err := listenModeSocket(path, uid, gid, 0o600)
	if err == nil {
		err = siftCredentials(conn)
		if err != nil {
			_ = conn.Close()
			_ = os.Remove(path)
		}
	}
	if err != nil {
		r.cfg.Log("no sift reports: %v", err)
		return
	}
	s := &siftReports{
		conn: conn, path: path, uid: uid, done: make(chan struct{}),
		tally: newSiftTally(SiftReportLimit, SiftReportWindow),
	}
	r.mu.Lock()
	if r.sift != nil || r.st == stateEnded {
		r.mu.Unlock()
		_ = conn.Close()
		_ = os.Remove(path)
		return
	}
	r.sift = s
	r.mu.Unlock()
	go r.readSift(s)
}

// siftNow is the clock of the rate; tests replace it.
var siftNow = time.Now

// readSift reads datagrams until the socket is closed. A datagram longer than
// proto.SiftDatagramBytes, from another user, or refused by siftreport.Parse is dropped.
func (r *Runner) readSift(s *siftReports) {
	defer close(s.done)
	buf := make([]byte, proto.SiftDatagramBytes+1)
	for {
		n, uid, err := siftRead(s.conn, buf)
		if err != nil {
			// Closed, or a socket fault: either way no more reports.
			return
		}
		if uid != s.uid || n > proto.SiftDatagramBytes {
			continue
		}
		m, ok := siftreport.Parse(buf[:n])
		if !ok {
			continue
		}
		if sum, send := s.tally.add(m, siftNow()); send && !r.sendSift(sum) {
			s.tally.restore(sum)
		}
	}
}

func (r *Runner) sendSift(m proto.SiftReport) bool {
	r.mu.Lock()
	f := r.onSift
	r.mu.Unlock()
	return f != nil && f(m)
}

// closeSiftReports closes the socket, waits for its reader and sends the sums not yet sent.
// It runs before the agent's exit is sent, so the host gets the last sums while the run is
// live.
func (r *Runner) closeSiftReports() {
	r.mu.Lock()
	s := r.sift
	r.sift = nil
	r.mu.Unlock()
	if s == nil {
		return
	}
	s.once.Do(func() {
		_ = s.conn.Close()
		_ = os.Remove(s.path)
	})
	<-s.done
	for _, m := range s.tally.drain() {
		if !r.sendSift(m) {
			r.cfg.Log("the last Sift sums of %s were not sent: the control channel is busy or down", m.Rule)
		}
	}
}
