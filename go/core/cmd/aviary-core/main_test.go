package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

const run1 = "run_01HZ0000000000000000000000"

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

type stand struct {
	t              *testing.T
	settings       settings
	log            *lockedBuffer
	records, calls string
	health         string
	stop           func() error
}

type lockedBuffer struct {
	mu sync.Mutex
	bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.Buffer.Write(p)
}

func newStand(t *testing.T) *stand {
	folder := t.TempDir()
	s := &stand{t: t, log: &lockedBuffer{}}
	s.settings = must(parse([]string{"--data", filepath.Join(folder, "data"), "--keys", filepath.Join(folder, "keys"), "--place-folder", filepath.Join(folder, "place"),
		"--listen-records", "127.0.0.1:0", "--listen-calls", "127.0.0.1:0", "--listen-health", "127.0.0.1:0", "--reserve", "65536"}, s.log))
	for _, path := range []string{s.settings.data, s.settings.keys, filepath.Join(s.settings.folder, "configmaps")} {
		must(0, os.MkdirAll(path, 0o700))
	}
	must(0, run(t.Context(), []string{"make-keys", s.settings.keys}, s.log))
	s.write("configmaps/place/trusted_since", time.Now().Add(-time.Hour).UTC().Format(time.RFC3339))
	return s
}

func (s *stand) write(path, content string) {
	path = filepath.Join(s.settings.folder, path)
	must(0, os.MkdirAll(filepath.Dir(path), 0o700))
	must(0, os.WriteFile(path, []byte(content), 0o600))
}

func (s *stand) start() {
	s.t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	up, done := make(chan bool), make(chan error, 1)
	go func() {
		done <- serve(ctx, s.settings, slog.New(slog.NewJSONHandler(s.log, nil)), func(records, calls, health string) {
			s.records, s.calls, s.health = records, calls, health
			close(up)
		})
	}()
	select {
	case <-up:
	case err := <-done:
		s.t.Fatal(err)
	}
	var once sync.Once
	var err error
	s.stop = func() error { once.Do(func() { cancel(); err = <-done }); return err }
	s.t.Cleanup(func() { _ = s.stop() })
}

func (s *stand) ask(path string) int {
	response, err := http.Get("http://" + s.health + path)
	if err != nil {
		return 0
	}
	_ = response.Body.Close()
	return response.StatusCode
}

func start() intake.Item {
	return intake.Item{Kind: intake.ItemStart, Actor: record.Actor{Kind: "person", ID: "alice", VouchedBy: "cluster"}, Start: record.Start{HeartbeatSeconds: 60, NoPolicy: true}}
}

func TestAKeeperAndTheWholeProgram(t *testing.T) {
	s := newStand(t)
	s.start()
	if s.ask("/healthz") != 200 || s.ask("/readyz") != 200 || s.ask("/other") != 404 {
		t.Error("the checks", s.ask("/healthz"), s.ask("/readyz"))
	}
	keys := core.FileKeys(s.settings.keys)
	own := must(session.NewKey())
	about := map[string]any{"id": run1, "uid": "u1", "created_by": "alice", "created_at": time.Now().UTC().Add(-time.Minute).Format(time.RFC3339),
		"keeper": 1, "keeper_key": session.PinOf(own.Leaf), "access": []any{}}
	fingerprint := ""
	for line := range strings.Lines(s.log.String()) {
		var entry struct{ Fingerprint string }
		if json.Unmarshal([]byte(line), &entry) == nil && entry.Fingerprint != "" {
			fingerprint = entry.Fingerprint
		}
	}
	client := intake.NewClient(s.records, own, fingerprint)
	defer client.Close()
	spool := strings.Repeat("ab", 16)
	if _, err := client.Hello(t.Context(), intake.Hello{Spool: spool}); err == nil {
		t.Fatal("a key that nobody names was let in")
	}
	s.write("configmaps/run-u1/run.json", string(must(json.Marshal(about))))
	time.Sleep(1100 * time.Millisecond) // a stranger is looked for once in a second
	if _, err := client.Hello(t.Context(), intake.Hello{Spool: spool}); err != nil {
		t.Fatal(err)
	}
	if taken, err := client.Send(t.Context(), intake.Batch{Spool: spool, First: 1, Items: []intake.Item{start()}}); err != nil || taken.Position != 1 {
		t.Fatal(taken, err)
	}
	if shown := must(os.ReadFile(filepath.Join(s.settings.folder, "configmaps/core-keys/keys.json"))); !bytes.Contains(shown, []byte("ML-DSA-87")) {
		t.Errorf("%s", shown)
	}
	client.Close()
	// Somebody with an access follows it, and does not hold the end of the core.
	person := must(session.NewKey())
	from := time.Now().UTC().Add(-time.Second)
	about["access"] = []any{map[string]any{"name": "a", "public_key": base64.StdEncoding.EncodeToString(person.Leaf.RawSubjectPublicKeyInfo), "role": "use",
		"created_by": "alice", "created_at": from.Format(time.RFC3339), "expires_at": from.Add(time.Hour).Format(time.RFC3339)}}
	s.write("configmaps/run-u1/run.json", string(must(json.Marshal(about))))
	time.Sleep(1100 * time.Millisecond)
	calls := http.Client{Transport: session.Client{Own: person, Fingerprint: fingerprint}.Transport(new(net.Dialer).DialContext, 1)}
	response, err := calls.Get("https://" + s.calls + "/runs/" + run1 + "/events/follow")
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatal(response, err)
	}
	defer func() { _ = response.Body.Close() }()
	if begin := must(bufio.NewReader(response.Body).ReadString('\n')); begin != "event: state\n" {
		t.Error(begin)
	}
	began := time.Now()
	if err := s.stop(); err != nil {
		t.Error("an orderly stop:", err)
	}
	if took := time.Since(began); took >= ending {
		t.Error("one that follows a run held the end of the core for", took)
	}
	if s.ask("/healthz") != 0 {
		t.Error("something still listens")
	}
	// It goes on where it was.
	s.start()
	again := intake.NewClient(s.records, own, fingerprint)
	defer again.Close()
	if w, err := again.Hello(t.Context(), intake.Hello{Spool: spool, Acknowledged: 1}); err != nil || w.Position != 1 {
		t.Error(w, err)
	}
	// No key is in the log, in any form.
	for _, name := range []string{"ml-dsa-87", "ecdsa-p384", "store-key"} {
		raw := must(os.ReadFile(filepath.Join(string(keys), name)))
		for form, text := range map[string]string{"raw": string(raw), "hex": hex.EncodeToString(raw), "base64": base64.StdEncoding.EncodeToString(raw)} {
			if strings.Contains(s.log.String(), text) {
				t.Errorf("the log has the key %s (%s)", name, form)
			}
		}
	}
}

// silent is a file of which a keeper sends the beginning and then nothing, on a connection that stays open.
type silent struct{ begun, end chan bool }

func (f silent) Read(into []byte) (int, error) {
	select {
	case f.begun <- true:
		return min(len(into), 100), nil
	case <-f.end:
		return 0, io.EOF
	}
}

func TestAnEndThatIsNotOrderly(t *testing.T) {
	before := ending
	ending = 500 * time.Millisecond
	defer func() { ending = before }()
	s := newStand(t)
	own := must(session.NewKey())
	s.write("configmaps/run-u1/run.json", string(must(json.Marshal(map[string]any{"id": run1, "uid": "u1", "created_by": "alice",
		"created_at": time.Now().UTC().Format(time.RFC3339), "keeper": 1, "keeper_key": session.PinOf(own.Leaf)}))))
	s.start()
	_, rest, _ := strings.Cut(s.log.String(), `"fingerprint":"`)
	fingerprint, _, _ := strings.Cut(rest, `"`)
	client := intake.NewClient(s.records, own, fingerprint)
	defer client.Close()
	if _, err := client.Hello(t.Context(), intake.Hello{Spool: strings.Repeat("ab", 16)}); err != nil {
		t.Fatal(err)
	}
	content := silent{make(chan bool), make(chan bool)}
	defer close(content.end)
	go func() { _, _ = client.PutFile(t.Context(), intake.FileUpload, "all", content) }()
	<-content.begun
	time.Sleep(200 * time.Millisecond)
	stopped := make(chan error, 1)
	go func() { stopped <- s.stop() }()
	select {
	case err := <-stopped:
		if err != nil {
			t.Error(err)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("one slow keeper holds the end of the core")
	}
}

func TestItDoesNotStart(t *testing.T) {
	for name, c := range map[string]struct {
		change func(s *stand)
		want   string
	}{
		"a key that others can read": {func(s *stand) { must(0, os.Chmod(filepath.Join(s.settings.keys, "store-key"), 0o644)) }, "can be read or changed by others"},
		"a missing key":              {func(s *stand) { must(0, os.Remove(filepath.Join(s.settings.keys, "ml-dsa-87"))) }, "ml-dsa-87 is missing"},
		"half a key":                 {func(s *stand) { must(0, os.Truncate(filepath.Join(s.settings.keys, "ecdsa-p384"), 20)) }, "seal keys"},
		"a damaged database": {func(s *stand) {
			must(0, os.WriteFile(filepath.Join(s.settings.data, "core.db"), bytes.Repeat([]byte("x"), 8192), 0o600))
		}, "core.db"},
		"a mark that is no mark": {func(s *stand) { s.write("mark", "{") }, "mark"},
		"other seal keys": {func(s *stand) {
			others := t.TempDir()
			must(core.MakeFileKeys(others))
			must(0, os.Rename(filepath.Join(s.settings.keys, "store-key"), filepath.Join(others, "store-key")))
			s.settings.keys = others
		}, "the seal keys have the fingerprint"},
		"the key of another store": {func(s *stand) {
			must(0, os.WriteFile(filepath.Join(s.settings.keys, "store-key"), bytes.Repeat([]byte{7}, 32), 0o600))
		}, "is not the one that this volume was made with"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newStand(t)
			s.start()
			must(0, s.stop())
			c.change(s)
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
			defer cancel()
			if err := serve(ctx, s.settings, slog.New(slog.DiscardHandler), nil); err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("%v", err)
			}
		})
	}
}

func TestFlags(t *testing.T) {
	data := t.TempDir()
	link := filepath.Join(t.TempDir(), "link")
	must(0, os.Symlink(data, link))
	for _, args := range [][]string{{"more"}, {"--quota", "0"}, {"--result-days", "0"}, {"--result-days", "3651"}, {"--reserve", "-1"}, {"--data", data, "--keys", data}, {"--data", data, "--keys", filepath.Join(data, "keys")},
		{"--data", data, "--keys", link}, {"--data", data, "--place-folder", filepath.Join(data, "p")}, {"--no-such-flag"}, {"--new-seal-keys", "yes"}} {
		if _, err := parse(args, &bytes.Buffer{}); err == nil {
			t.Errorf("%q was taken", args)
		}
	}
	if s, err := parse([]string{"--data", data, "--keys", data + "-keys"}, &bytes.Buffer{}); err != nil || s.records != ":8445" {
		t.Error(s, err)
	}
	if run(t.Context(), []string{"make-keys"}, &bytes.Buffer{}) == nil {
		t.Error("keys without a folder")
	}
}
