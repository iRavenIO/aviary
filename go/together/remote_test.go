package together

import (
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

// remote is the program av-remote, and this test is the daemon of a Mac: go/client/internal/remote/SPEC.md. On a Mac it
// runs under the profile that the daemon gives it.
type remote struct {
	*process
	folder string
	line   *os.File
	next   int
}

type said struct {
	Type string          `json:"type"`
	ID   int             `json:"id"`
	Body json.RawMessage `json:"body"`
}

// newRemote starts the helper. relay is the one port of this machine that it may reach.
func newRemote(t *testing.T, relay string) *remote {
	t.Helper()
	real := func(path string) string { return must[string](t)(filepath.EvalSymlinks(path)) }
	r := &remote{folder: real(t.TempDir())}
	helper := real(program(t, "av-remote"))
	args := []string{helper, "--socket-fd", "3", "--folder", r.folder}
	if runtime.GOOS == "darwin" {
		profile := must[string](t)(filepath.Abs("../../sandbox/remote.sb"))
		args = append([]string{"/usr/bin/sandbox-exec", "-D", "HELPER=" + helper, "-D", "HELPER_DIR=" + filepath.Dir(helper), "-D", "FOLDER=" + r.folder, "-D", "RELAY=localhost:" + relay[strings.LastIndex(relay, ":")+1:], "-f", profile}, args...)
	}
	ours, theirs := sockets(t, syscall.SOCK_STREAM)
	c := exec.Command(args[0], args[1:]...)
	c.ExtraFiles = []*os.File{theirs}
	r.line, r.process = ours, start(t, "av-remote", c)
	return r
}

func (r *remote) read() (s said) {
	r.t.Helper()
	head := make([]byte, 4)
	if _, err := io.ReadFull(r.line, head); err != nil {
		r.t.Fatal("av-remote: ", err)
	}
	b := make([]byte, binary.BigEndian.Uint32(head))
	if _, err := io.ReadFull(r.line, b); err != nil {
		r.t.Fatal(err)
	}
	if err := json.Unmarshal(b, &s); err != nil {
		r.t.Fatal(err)
	}
	return s
}

func (r *remote) say(kind string, body any) int {
	r.t.Helper()
	r.next++
	b := asJSON(r.t, map[string]any{"version": 1, "type": kind, "id": r.next, "body": body})
	if _, err := r.line.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(b))), b...)); err != nil { //nolint:gosec // small
		r.t.Fatal(err)
	}
	return r.next
}

// ask waits for the answer. Nothing else is open meanwhile.
func (r *remote) ask(kind string, body any) (answer map[string]any) {
	r.t.Helper()
	id := r.say(kind, body)
	s := r.read()
	if s.ID != id || s.Type != "answer" {
		r.t.Fatalf("%s: %s %.500s", kind, s.Type, s.Body)
	}
	if err := json.Unmarshal(s.Body, &answer); err != nil {
		r.t.Fatal(err)
	}
	return answer
}

// The daemon's helper follows a run at the real core with a key that it made itself, over the death of that core, and
// checks the log and takes the result.
func TestTheHelperOfTheMacFollowsARun(t *testing.T) {
	t.Parallel()
	p := begin(t, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}},
		append([]string{"fetch"}, slices.Repeat([]string{listed}, 60)...)...)
	r := newRemote(t, p.core.calls)
	if s := r.read(); s.Type != "hello" {
		t.Fatal(s.Type)
	}
	key := r.ask("new-key", map[string]any{})
	c := p.core
	c.lets(key["public_key"].(string))
	p.secrets["the key of the access"] = []string{strings.Split(key["key"].(string), "\n")[1]}
	r.ask("open", map[string]any{"key": key["key"], "place": map[string]string{"server": "https://" + c.calls, "fingerprint": c.fingerprint, "identity": read(t, c.folder+"/identity.json")}})

	follow := r.say("follow", map[string]any{"run": runID, "after": 0})
	var records []entry
	breaks, killed := 0, false
	for over := false; !over; {
		s := r.read()
		if s.ID != follow {
			t.Fatalf("%+v", s)
		}
		switch s.Type {
		case "answer":
			over = true
			var end struct{ Record, Verified int }
			if err := json.Unmarshal(s.Body, &end); err != nil || end.Record != len(records) || end.Verified != end.Record {
				t.Errorf("%s after %d records", s.Body, len(records))
			}
		case "waiting":
			breaks++
			if killed && len(c.all) == 1 {
				c.start()
			}
		case "error": // the core does not know the access yet
			if len(records) > 0 {
				t.Fatalf("%s", s.Body)
			}
			time.Sleep(200 * time.Millisecond)
			follow = r.say("follow", map[string]any{"run": runID, "after": 0})
		case "event":
			var e struct {
				Kind   string `json:"kind"`
				Record int    `json:"record"`
				Data   []byte `json:"data"`
			}
			if err := json.Unmarshal(s.Body, &e); err != nil {
				t.Fatal(err)
			}
			if e.Kind != "record" {
				continue
			}
			var one entry
			if err := json.Unmarshal(e.Data, &one); err != nil || e.Record != len(records)+1 || one.Seq != e.Record {
				t.Fatalf("record %d after %d: %v", e.Record, len(records), err)
			}
			records = append(records, one)
			if len(records) > 20 && !killed {
				killed = true
				c.now.signal(syscall.SIGKILL)
				c.now.ends()
			}
		default:
			t.Fatalf("%s %s", s.Type, s.Body)
		}
	}
	if last := records[len(records)-1]; !killed || breaks == 0 || last.Attrs["marker"] != "end" {
		t.Errorf("killed %v, %d breaks, the last record is %+v", killed, breaks, last)
	}
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	if v := r.ask("verify", map[string]any{"run": runID}); v["good"] != true || v["records"] != float64(len(records)) {
		t.Errorf("%v, not %d records", v, len(records))
	}
	r.ask("result", map[string]any{"run": runID})
	r.ask("export", map[string]any{"run": runID, "file": "log.jsonl"})
	if v := r.ask("verify", map[string]any{"run": runID, "file": "log.jsonl"}); v["good"] != true {
		t.Error(v)
	}
	if all := p.records(); len(all) != len(records) {
		t.Errorf("the log has %d records, and the helper gave %d", len(all), len(records))
	}
	nowhere(t, p.secrets, []string{p.folder, r.folder}, append(p.all(), r.process), p.folder+"/keeper/tls.key", p.folder+"/guest/tls.key", p.folder+"/probe/tls.key")
	_ = r.line.Close()
	select {
	case <-r.done:
	case <-time.After(20 * time.Second):
		t.Error("av-remote goes on without its daemon")
	}
}
