package main

import (
	"bytes"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
	api "github.com/iRavenIO/aviary/go/run"
)

// The program aviary-run follows a run of this program, takes its result, exports its log and verifies it: straight, and
// through a relay that passes bytes behind something that asks for a token. The output of the run's program is the
// keeper's, so what follow says of it is that it is not whole.
func TestAviaryRunWithThisCore(t *testing.T) {
	program := filepath.Join(t.TempDir(), "aviary-run")
	if text, err := exec.Command("go", "build", "-o", program, "github.com/iRavenIO/aviary/go/client/cmd/aviary-run").CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, text)
	}
	s := newStand(t)
	folder := t.TempDir()
	file := func(name string, text []byte) string {
		must(0, os.WriteFile(filepath.Join(folder, name), text, 0o600))
		return name
	}
	var identity, said bytes.Buffer
	must(0, writeIdentity(core.FileKeys(s.settings.keys), &identity, &said))
	_, fingerprint, _ := strings.Cut(strings.TrimSpace(said.String()), ": ")
	file("core.json", identity.Bytes())
	public := strings.TrimSpace(string(must(exec.Command(program, "key", "--to", filepath.Join(folder, "key.pem")).Output())))

	keeper := must(session.NewKey())
	from := time.Now().UTC().Add(-time.Second)
	shown := api.Run{ID: run1, State: api.Waiting, StateSince: api.Time{Time: from}, CreatedAt: api.Time{Time: from}, Level: "vm", Interaction: "none", Life: "task",
		CreatedBy: api.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}, Program: api.Program{Kind: api.KindCommand}}
	describe := func(until time.Time) {
		s.write("configmaps/run-u1/run.json", string(must(json.Marshal(map[string]any{"id": run1, "uid": "u1", "created_by": "alice", "run": shown,
			"created_at": from.Format(time.RFC3339), "keeper": 1, "keeper_key": session.PinOf(keeper.Leaf),
			"access": []any{map[string]any{"name": "a", "public_key": public, "role": "use", "created_by": "alice",
				"created_at": from.Format(time.RFC3339), "expires_at": until.Format(time.RFC3339)}}}))))
	}
	describe(from.Add(time.Hour))
	s.start()
	k := intake.NewClient(s.records, keeper, fingerprint)
	defer k.Close()
	spool := strings.Repeat("ab", 16)
	must(k.Hello(t.Context(), intake.Hello{Spool: spool}))
	must(k.Send(t.Context(), intake.Batch{Spool: spool, First: 1, Items: []intake.Item{start()}}))

	relay := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer of-the-cluster" || r.URL.Path != "/relay/core" || r.Header.Get("Upgrade") != "aviary-session/1" {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		far := must(net.Dial("tcp", s.calls))
		near, buffered, err := http.NewResponseController(w).Hijack()
		must(0, err)
		must(io.WriteString(near, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: aviary-session/1\r\n\r\n"))
		var both sync.WaitGroup
		both.Go(func() { _, _ = io.Copy(far, buffered); _ = far.Close() })
		both.Go(func() { _, _ = io.Copy(near, far); _ = near.Close() })
		both.Wait()
	}))
	relay.StartTLS()
	defer relay.Close()
	file("ca.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: relay.Certificate().Raw}))
	file("token", []byte("of-the-cluster"))
	common := client.Place{KeyFile: "key.pem", Fingerprint: fingerprint, IdentityFile: "core.json"}
	straight, behind := common, common
	straight.Server = "https://" + s.calls
	behind.Relay, behind.CAFile, behind.TokenFile = relay.URL+"/relay", "ca.pem", "token"
	places := map[string]string{"straight": filepath.Join(folder, file("straight.json", must(json.Marshal(straight)))),
		"relay": filepath.Join(folder, file("behind.json", must(json.Marshal(behind))))}
	call := func(out io.Writer, place, command string, args ...string) (code int, trouble string) {
		var b bytes.Buffer
		c := exec.CommandContext(t.Context(), program, append(append([]string{command, "--place", places[place]}, args...), run1)...)
		c.Stdout, c.Stderr = out, &b
		err := c.Run()
		var exit *exec.ExitError
		if err != nil && !errors.As(err, &exit) {
			t.Fatal(err)
		}
		return c.ProcessState.ExitCode(), b.String()
	}

	// Two follow while the run lives, one on each way, and hear its end.
	type heard struct {
		way, out, trouble string
		code              int
	}
	follows := make(chan heard, 2)
	seen := &lockedBuffer{}
	for way := range places {
		go func() {
			out := &lockedBuffer{}
			code, trouble := call(io.MultiWriter(out, seen), way, "follow", "--json")
			follows <- heard{way, out.String(), trouble, code}
		}()
	}
	for until := time.Now().Add(time.Minute); ; time.Sleep(20 * time.Millisecond) {
		seen.mu.Lock()
		running := strings.Count(seen.Buffer.String(), `"state":"running"`)
		seen.mu.Unlock()
		if running == 2 {
			break
		} else if time.Now().After(until) {
			t.Fatal("nobody follows")
		}
	}
	result := must(json.Marshal(api.Result{RunID: run1, FromMachine: true, Complete: true, CollectedAt: api.Time{Time: from}}))
	patch := []byte("--- a\n+++ b\n")
	must(k.PutFile(t.Context(), intake.FileResult, "patch", bytes.NewReader(patch)))
	must(k.PutFile(t.Context(), intake.FileResult, "result.json", bytes.NewReader(result)))
	must(k.Send(t.Context(), intake.Batch{Spool: spool, First: 2, Items: []intake.Item{{Kind: intake.ItemEnd, End: record.End{State: "completed"}}}}))
	for range places {
		h := <-follows
		if h.code != 70 || !strings.Contains(h.out, `"state":"running"`) || !strings.Contains(h.out, `"state":"completed"`) || !strings.Contains(h.out, `"event":"incomplete"`) {
			t.Error(h.way, h.code, h.out, h.trouble)
		}
	}
	for way := range places {
		to := filepath.Join(folder, "out-"+way)
		if code, trouble := call(io.Discard, way, "result", "--to", to); code != 0 || !bytes.Equal(must(os.ReadFile(filepath.Join(to, "changes.patch"))), patch) {
			t.Error(way, code, trouble)
		}
		kept := filepath.Join(folder, "log-"+way)
		if code, trouble := call(io.Discard, way, "verify", "--to", kept); code != 0 {
			t.Error(way, code, trouble)
		}
		if info, err := os.Stat(kept); err != nil || info.Size() == 0 {
			t.Error(way, "no export", err)
		}
	}
	// The access is taken away: nothing more, as soon as the core has read the place again.
	describe(time.Now().Add(-time.Second))
	for until := time.Now().Add(time.Minute); ; {
		var out bytes.Buffer
		code, _ := call(&out, "straight", "status")
		if code == 69 && out.Len() == 0 {
			break
		} else if time.Now().After(until) {
			t.Fatal("an access that is over still shows the run:", code, out.String())
		}
	}
}
