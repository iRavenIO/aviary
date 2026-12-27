package run

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/siftreport"
)

// The kernel names a datagram's sender only on Linux, so these tests replace siftRead: the
// first byte of a test datagram says who sent it, 'A' the agent's user, anything else another
// user. siftreport_linux_test.go checks the real credentials.
const siftTestUID = 4242

func fakeSiftRead(conn *net.UnixConn, buf []byte) (int, int, error) {
	tmp := make([]byte, len(buf)+1)
	n, err := conn.Read(tmp)
	if err != nil || n == 0 {
		return 0, -1, err
	}
	uid := -1
	if tmp[0] == 'A' {
		uid = siftTestUID
	}
	return copy(buf, tmp[1:n]), uid, nil
}

type siftSink struct {
	down atomic.Bool // the control channel is busy or down: every send fails
	mu   sync.Mutex
	got  []proto.SiftReport
	seen chan proto.SiftReport
}

func (s *siftSink) all() []proto.SiftReport {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]proto.SiftReport(nil), s.got...)
}

func siftRunner(t *testing.T) (*Runner, string, *siftSink) {
	t.Helper()
	old, oldNow := siftRead, siftNow
	siftRead = fakeSiftRead
	frozen := time.Unix(1_700_000_000, 0)
	siftNow = func() time.Time { return frozen }
	t.Cleanup(func() { siftRead, siftNow = old, oldNow })
	dir, err := os.MkdirTemp("/tmp", "avs")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	path := filepath.Join(dir, "d", "s.sock")
	r := New(Config{SiftSocket: path, Log: func(string, ...any) {}})
	sink := &siftSink{seen: make(chan proto.SiftReport, 1024)}
	r.OnSift(func(m proto.SiftReport) bool {
		if sink.down.Load() {
			return false
		}
		sink.mu.Lock()
		sink.got = append(sink.got, m)
		sink.mu.Unlock()
		sink.seen <- m
		return true
	})
	r.openSiftReports(siftTestUID, os.Getgid())
	t.Cleanup(r.closeSiftReports)
	return r, path, sink
}

func siftDatagram(rule string, in, out, lines int64) []byte {
	return siftreport.Encode(siftreport.Report{Rule: rule, BytesIn: in, BytesOut: out, LinesLeftOut: lines})
}

// Negative: a datagram from another user, one too long, bad JSON, an unknown rule, negative
// and huge numbers, bytesOut above bytesIn, a float, an extra key and null are all dropped;
// only the two good reports are sent, each as it came (the rate is far from its limit).
func TestSiftReportsSendOnlyCheckedReports(t *testing.T) {
	_, path, sink := siftRunner(t)
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("socket mode %v, %v", info, err)
	}
	good := siftDatagram("go-test", 1000, 100, 40)
	bad := [][]byte{
		append([]byte("X"), good...), // another user, the same bytes
		append([]byte("A"), []byte(`{"rule":"go-test","bytesIn":1,"bytesOut":0,"linesLeftOut":0,"pad":"`+
			strings.Repeat("p", 600)+`"}`)...),
		[]byte(`A{"rule":"go-test",`),
		[]byte(`A{"rule":"rm-rf","bytesIn":1,"bytesOut":0,"linesLeftOut":0}`),
		[]byte(`A{"rule":"go-test","bytesIn":-1,"bytesOut":0,"linesLeftOut":0}`),
		[]byte(`A{"rule":"go-test","bytesIn":16777217,"bytesOut":0,"linesLeftOut":0}`),
		[]byte(`A{"rule":"go-test","bytesIn":99999999999999999999,"bytesOut":0,"linesLeftOut":0}`),
		[]byte(`A{"rule":"go-test","bytesIn":10,"bytesOut":11,"linesLeftOut":0}`),
		[]byte(`A{"rule":"go-test","bytesIn":10,"bytesOut":1,"linesLeftOut":16777217}`),
		[]byte(`A{"rule":"go-test","bytesIn":1e3,"bytesOut":0,"linesLeftOut":0}`),
		[]byte(`A{"rule":"go-test","bytesIn":10,"bytesOut":1,"linesLeftOut":0,"x":1}`),
		[]byte(`A{"rule":"go-test","bytesIn":null,"bytesOut":0,"linesLeftOut":0}`),
		[]byte(`A{"Rule":"go-test","bytesIn":10,"bytesOut":1,"linesLeftOut":0}`),
		[]byte("A\xff\xfe"),
	}
	sendDatagram(t, path, append([]byte("A"), good...))
	for _, b := range bad {
		sendDatagram(t, path, b)
	}
	sendDatagram(t, path, append([]byte("A"), siftDatagram("generic", 5, 5, 0)...))
	<-sink.seen
	<-sink.seen
	got := sink.all()
	want := []proto.SiftReport{
		{Rule: "go-test", Calls: 1, BytesIn: 1000, BytesOut: 100, LinesLeftOut: 40},
		{Rule: "generic", Calls: 1, BytesIn: 5, BytesOut: 5},
	}
	if len(got) != 2 || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("sent %+v, want %+v", got, want)
	}
}

func pendingCalls(r *Runner) int64 {
	r.mu.Lock()
	s := r.sift
	r.mu.Unlock()
	s.tally.mu.Lock()
	defer s.tally.mu.Unlock()
	var n int64
	for _, m := range s.tally.pending {
		n += m.Calls
	}
	return n
}

// Negative: a flood within one window sends SiftReportLimit messages; the rest is kept in the
// sums and sent when the socket closes, before the exit, so no call is lost.
func TestSiftReportsFloodIsBoundedAndSumsKept(t *testing.T) {
	r, path, sink := siftRunner(t)
	const flood = 3 * SiftReportLimit
	for range flood {
		sendDatagram(t, path, append([]byte("A"), siftDatagram("pytest", 10, 4, 1)...))
	}
	for range SiftReportLimit {
		<-sink.seen
	}
	for pendingCalls(r) != flood-SiftReportLimit {
		time.Sleep(time.Millisecond)
	}
	r.closeSiftReports()
	got := sink.all()
	if len(got) != SiftReportLimit+1 {
		t.Fatalf("sent %d messages, want %d", len(got), SiftReportLimit+1)
	}
	last := got[len(got)-1]
	want := proto.SiftReport{Rule: "pytest", Calls: flood - SiftReportLimit,
		BytesIn: 10 * (flood - SiftReportLimit), BytesOut: 4 * (flood - SiftReportLimit),
		LinesLeftOut: flood - SiftReportLimit}
	if last != want {
		t.Fatalf("last %+v, want %+v", last, want)
	}
}

// Negative: after the socket closed (the run ended) a report finds no socket, sends nothing
// and does not block; before the socket opens (the run is not ready) the same.
func TestSiftReportsBeforeOpenAndAfterClose(t *testing.T) {
	r, path, sink := siftRunner(t)
	r.closeSiftReports()
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("socket still there: %v", err)
	}
	siftreport.Send(path, siftreport.Report{Rule: "go-test", BytesIn: 1})
	r.closeSiftReports()
	if got := sink.all(); len(got) != 0 {
		t.Fatalf("sent %+v", got)
	}
	fresh := New(Config{SiftSocket: path, Log: func(string, ...any) {}})
	fresh.OnSift(func(proto.SiftReport) bool {
		t.Error("a report before the socket opened")
		return true
	})
	siftreport.Send(path, siftreport.Report{Rule: "go-test", BytesIn: 1})
	fresh.closeSiftReports()
}

// Negative: sums saturate at the bounds of the message, so a long flood never overflows and
// the sum stays a valid message.
func TestSiftSumsSaturate(t *testing.T) {
	big := proto.SiftReport{Rule: "tsc", Calls: proto.SiftCallsMax - 1,
		BytesIn:      (proto.SiftCallsMax - 1) * proto.SiftBytesMax,
		BytesOut:     (proto.SiftCallsMax - 1) * proto.SiftBytesMax,
		LinesLeftOut: (proto.SiftCallsMax - 1) * proto.SiftLinesMax}
	one := proto.SiftReport{Rule: "tsc", Calls: 1, BytesIn: proto.SiftBytesMax,
		BytesOut: proto.SiftBytesMax, LinesLeftOut: proto.SiftLinesMax}
	sum := addSift(addSift(addSift(big, one), one), one)
	if sum.Calls != proto.SiftCallsMax || sum.BytesIn != proto.SiftCallsMax*proto.SiftBytesMax {
		t.Fatalf("sum %+v", sum)
	}
	if err := sum.Validate(); err != nil {
		t.Fatal(err)
	}
	tally := newSiftTally(1, time.Second)
	at := time.Unix(100, 0)
	if _, ok := tally.add(one, at); !ok {
		t.Fatal("the first report of a window is not sent")
	}
	if _, ok := tally.add(one, at.Add(time.Second-1)); ok {
		t.Fatal("a report over the rate is sent")
	}
	if m, ok := tally.add(one, at.Add(time.Second)); !ok || m.Calls != 2 {
		t.Fatalf("the next window sends %+v, %v", m, ok)
	}
}

// While the control channel is busy or down nothing is lost and
// nothing is kept outside the tally; the sums go with the next send once it is back.
func TestSiftReportsWaitForTheChannel(t *testing.T) {
	r, path, sink := siftRunner(t)
	sink.down.Store(true)
	for range 40 {
		sendDatagram(t, path, append([]byte("A"), siftDatagram("rg", 10, 2, 1)...))
	}
	for pendingCalls(r) != 40 {
		time.Sleep(time.Millisecond)
	}
	sink.down.Store(false)
	sendDatagram(t, path, append([]byte("A"), siftDatagram("rg", 10, 2, 1)...))
	got := <-sink.seen
	want := proto.SiftReport{Rule: "rg", Calls: 41, BytesIn: 410, BytesOut: 82, LinesLeftOut: 41}
	if got != want {
		t.Fatalf("sent %+v, want %+v", got, want)
	}
}
