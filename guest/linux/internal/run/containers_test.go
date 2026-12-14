package run

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

const (
	ctIDA = "aaaaaaaaaaaa0000"
	ctIDB = "bbbbbbbbbbbb1111"
)

// fakePodman serves h on <dir>/<uid>/podman/podman.sock and records every
// request path.
type fakePodman struct {
	dir   string
	mu    sync.Mutex
	paths []string
}

func (f *fakePodman) seen() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.paths...)
}

func startFakePodman(t *testing.T, h http.HandlerFunc) *fakePodman {
	t.Helper()
	// A short path: a Unix socket path is at most 104 bytes on macOS.
	dir, err := os.MkdirTemp("/tmp", "ct")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	podman := filepath.Join(dir, strconv.Itoa(os.Getuid()), "podman")
	if err := os.MkdirAll(podman, 0o700); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", filepath.Join(podman, "podman.sock"))
	if err != nil {
		t.Fatal(err)
	}
	f := &fakePodman{dir: dir}
	srv := &http.Server{ReadHeaderTimeout: 5 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.paths = append(f.paths, r.Method+" "+r.URL.RequestURI())
		f.mu.Unlock()
		h(w, r)
	})}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	return f
}

type sink struct {
	mu     sync.Mutex
	msgs   []proto.GuestControl
	got    chan struct{}
	refuse bool
}

func newSink() *sink { return &sink{got: make(chan struct{}, 1024)} }

func (s *sink) send(m proto.GuestControl) bool {
	s.mu.Lock()
	if s.refuse {
		s.mu.Unlock()
		return false
	}
	s.msgs = append(s.msgs, m)
	s.mu.Unlock()
	s.got <- struct{}{}
	return true
}

func (s *sink) all() []proto.GuestControl {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]proto.GuestControl(nil), s.msgs...)
}

func (s *sink) wait(t *testing.T, n int) {
	t.Helper()
	deadline := time.After(10 * time.Second)
	for len(s.all()) < n {
		select {
		case <-s.got:
		case <-deadline:
			t.Fatalf("%d messages, want %d", len(s.all()), n)
		}
	}
}

func listJSON(entries ...map[string]any) []byte {
	b, _ := json.Marshal(entries)
	return b
}

func entry(id, name, state string) map[string]any {
	return map[string]any{"Id": id, "Names": []string{name}, "Image": "docker.io/library/nginx:latest",
		"State": state, "ExitCode": 0, "StartedAt": 1700000000,
		"Labels": map[string]string{"com.docker.compose.project": "app"},
		"Ports":  []map[string]any{{"host_ip": "127.0.0.1", "host_port": 8080, "container_port": 80, "protocol": "tcp"}}}
}

func newTestWatcher(f *fakePodman, s *sink) *ContainerWatcher {
	return NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: f.dir, Send: s.send,
		Interval: 50 * time.Millisecond})
}

func TestContainersListCleansAgentData(t *testing.T) {
	list := []map[string]any{
		entry(ctIDA, "/web\x1b[2J\u202e", "running"),
		entry("../../images/x", "bad", "running"),
		entry("AAAAAAAAAAAA", "upper", "running"),
		entry(ctIDA+"/start", "slash", "running"),
		entry(ctIDB, strings.Repeat("n", 1000), "paused"),
	}
	list = append(list, entry(ctIDA, "twice", "running")) // review N-1: dropped
	list[4]["ExitCode"] = 999
	list[4]["StartedAt"] = -5
	odd := entry("cccccccccccc", "odd", "dead")
	odd["Labels"] = map[string]string{"io.podman.compose.project": "pc"}
	list = append(list, odd)
	for i := range 250 {
		list = append(list, entry(fmt.Sprintf("%012x", 0xd00000+i), "many", "exited"))
	}
	f := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(listJSON(list...)) })
	w := newTestWatcher(f, newSink())
	defer w.Close()
	rows, err := w.List(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != proto.ContainerRows {
		t.Fatalf("%d rows", len(rows))
	}
	if err := (proto.Containers{Rows: rows}).Validate(); err != nil {
		t.Fatal(err)
	}
	a, b, c := rows[0], rows[1], rows[2]
	if a.ID != ctIDA || a.Name != `web [2J\u{202E}` || a.Ports != "127.0.0.1:8080->80/tcp" || a.Project != "app" {
		t.Errorf("row %#v", a)
	}
	if b.ID != ctIDB || b.State != "running" || b.ExitCode != -1 || b.StartedAt != 0 || len(b.Name) > proto.ContainerTextBytes {
		t.Errorf("row %#v", b)
	}
	if c.State != "exited" || c.Project != "pc" {
		t.Errorf("row %#v", c)
	}
}

func TestContainersWatchSendsOnChange(t *testing.T) {
	var mu sync.Mutex
	state := "running"
	f := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		_, _ = w.Write(listJSON(entry(ctIDA, "web", state)))
	})
	s := newSink()
	w := newTestWatcher(f, s)
	defer w.Close()
	w.Watch(true)
	s.wait(t, 1)
	time.Sleep(200 * time.Millisecond) // several reads of the same list
	if n := len(s.all()); n != 1 {
		t.Fatalf("%d messages for one unchanged list", n)
	}
	mu.Lock()
	state = "exited"
	mu.Unlock()
	s.wait(t, 2)
	if m := s.all()[1].(proto.Containers); m.Rows[0].State != "exited" {
		t.Fatalf("%#v", m)
	}
	w.Watch(false)
	time.Sleep(100 * time.Millisecond)
	before := len(f.seen())
	time.Sleep(200 * time.Millisecond)
	if len(f.seen()) != before {
		t.Fatal("reads go on after the watch stopped")
	}
}

// TestContainerActionOnlyOnListedID is a negative test of task K4: an action
// on an id that is not in the last list sent, or that is not a container id,
// reaches no Podman.
func TestContainerActionOnlyOnListedID(t *testing.T) {
	f := startFakePodman(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			_, _ = w.Write(listJSON(entry(ctIDA, "web", "running")))
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
	s := newSink()
	w := newTestWatcher(f, s)
	defer w.Close()
	ctx := context.Background()
	if err := w.Act(ctx, proto.ContainerAction{ID: ctIDA, Action: "stop"}); !errors.Is(err, ErrContainerUnknown) {
		t.Fatalf("before any list: %v", err)
	}
	w.Watch(true)
	s.wait(t, 1)
	w.Watch(false)
	for _, a := range []proto.ContainerAction{
		{ID: ctIDB, Action: "stop"},
		{ID: ctIDA + "/../" + ctIDB, Action: "stop"},
		{ID: ctIDA, Action: "kill"},
		{ID: "../" + ctIDA, Action: "remove"},
	} {
		if err := w.Act(ctx, a); err == nil {
			t.Errorf("acted on %#v", a)
		}
	}
	for _, p := range f.seen() {
		if !strings.HasPrefix(p, "GET ") {
			t.Fatalf("a refused action reached Podman: %s", p)
		}
	}
	if err := w.Act(ctx, proto.ContainerAction{ID: ctIDA, Action: "restart"}); err != nil {
		t.Fatal(err)
	}
	if err := w.Act(ctx, proto.ContainerAction{ID: ctIDA, Action: "remove"}); err != nil {
		t.Fatal(err)
	}
	seen := strings.Join(f.seen(), "\n")
	if !strings.Contains(seen, "POST /containers/"+ctIDA+"/restart") ||
		!strings.Contains(seen, "DELETE /containers/"+ctIDA+"?force=1") {
		t.Fatalf("requests:\n%s", seen)
	}
}

// TestContainerSocketChecks: the watcher connects only to a socket of the
// agent's uid, never through a symlink, and only to a peer of that uid.
func TestContainerSocketChecks(t *testing.T) {
	ok := func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("[]")) }
	t.Run("other uid", func(t *testing.T) {
		f := startFakePodman(t, ok)
		other := os.Getuid() + 1
		if err := os.Symlink(strconv.Itoa(os.Getuid()), filepath.Join(f.dir, strconv.Itoa(other))); err != nil {
			t.Fatal(err)
		}
		w := NewContainerWatcher(ContainerConfig{UID: other, RunUserDir: f.dir})
		defer w.Close()
		if _, err := w.List(context.Background()); err == nil {
			t.Fatal("read a socket through a symlinked user folder")
		}
		if len(f.seen()) != 0 {
			t.Fatal("a request reached the socket")
		}
		// A real folder of the other uid's name, owned by this user.
		if err := os.Remove(filepath.Join(f.dir, strconv.Itoa(other))); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(filepath.Join(f.dir, strconv.Itoa(other)), 0o700); err != nil {
			t.Fatal(err)
		}
		if _, err := w.List(context.Background()); !errors.Is(err, ErrContainerSocket) {
			t.Fatalf("a folder of another owner: %v", err)
		}
	})
	t.Run("symlinked socket", func(t *testing.T) {
		target := startFakePodman(t, ok)
		dir, err := os.MkdirTemp("/tmp", "ct")
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = os.RemoveAll(dir) }()
		podman := filepath.Join(dir, strconv.Itoa(os.Getuid()), "podman")
		if err := os.MkdirAll(podman, 0o700); err != nil {
			t.Fatal(err)
		}
		real := filepath.Join(target.dir, strconv.Itoa(os.Getuid()), "podman", "podman.sock")
		if err := os.Symlink(real, filepath.Join(podman, "podman.sock")); err != nil {
			t.Fatal(err)
		}
		w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: dir})
		defer w.Close()
		if _, err := w.List(context.Background()); !errors.Is(err, ErrContainerSocket) {
			t.Fatalf("followed a symlinked socket: %v", err)
		}
		if len(target.seen()) != 0 {
			t.Fatal("a request reached the symlink's target")
		}
	})
	t.Run("symlinked podman folder", func(t *testing.T) {
		target := startFakePodman(t, ok)
		dir, err := os.MkdirTemp("/tmp", "ct")
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = os.RemoveAll(dir) }()
		user := filepath.Join(dir, strconv.Itoa(os.Getuid()))
		if err := os.MkdirAll(user, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(target.dir, strconv.Itoa(os.Getuid()), "podman"), filepath.Join(user, "podman")); err != nil {
			t.Fatal(err)
		}
		w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: dir})
		defer w.Close()
		if _, err := w.List(context.Background()); !errors.Is(err, ErrContainerSocket) {
			t.Fatalf("followed a symlinked folder: %v", err)
		}
		if len(target.seen()) != 0 {
			t.Fatal("a request reached the symlink's target")
		}
	})
	t.Run("peer of another uid", func(t *testing.T) {
		f := startFakePodman(t, ok)
		w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: f.dir,
			PeerUID: func(*net.UnixConn) (int, error) { return 0, nil }})
		defer w.Close()
		if _, err := w.List(context.Background()); !errors.Is(err, ErrContainerSocket) {
			t.Fatalf("talked to a peer of uid 0: %v", err)
		}
		if len(f.seen()) != 0 {
			t.Fatal("a request reached the socket")
		}
	})
	t.Run("real peer check", func(t *testing.T) {
		f := startFakePodman(t, ok)
		w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: f.dir})
		defer w.Close()
		if _, err := w.List(context.Background()); err != nil {
			t.Fatalf("the agent's own socket: %v", err)
		}
	})
	t.Run("no redirect", func(t *testing.T) {
		f := startFakePodman(t, func(w http.ResponseWriter, r *http.Request) {
			if strings.Contains(r.URL.Path, "libpod") {
				http.Redirect(w, r, "/elsewhere", http.StatusFound)
				return
			}
			_, _ = w.Write([]byte("[]"))
		})
		w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: f.dir})
		defer w.Close()
		if _, err := w.List(context.Background()); err == nil {
			t.Fatal("a redirect was taken as the list")
		}
		for _, p := range f.seen() {
			if strings.Contains(p, "elsewhere") {
				t.Fatal("followed a redirect")
			}
		}
	})
	t.Run("answer over the bound", func(t *testing.T) {
		f := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte("[" + strings.Repeat(" ", ContainerListBytes) + "]"))
		})
		w := NewContainerWatcher(ContainerConfig{UID: os.Getuid(), RunUserDir: f.dir})
		defer w.Close()
		if _, err := w.List(context.Background()); err == nil {
			t.Fatal("read an answer over the bound")
		}
	})
}

func muxFrame(stream byte, payload []byte) []byte {
	h := make([]byte, 8, 8+len(payload))
	h[0] = stream
	binary.BigEndian.PutUint32(h[4:], uint32(len(payload)))
	return append(h, payload...)
}

// TestContainerLogChunks: the log goes out as bytes, in chunks of at most
// proto.ContainerLogBytes, numbered from 0, without the stream headers.
func TestContainerLogChunks(t *testing.T) {
	big := bytes.Repeat([]byte{0xff, 0x00, '\n', 0x1b}, 25_000) // 100,000 bytes
	stream := append(muxFrame(1, []byte("hello\n")), muxFrame(2, big)...)
	var once sync.Once
	f := startFakePodman(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/libpod/containers/json"):
			_, _ = w.Write(listJSON(entry(ctIDA, "web", "running"), entry(ctIDB, "db", "running")))
		case strings.HasSuffix(r.URL.Path, "/json"):
			_, _ = w.Write([]byte(`{"Config":{"Tty":false}}`))
		case strings.HasSuffix(r.URL.Path, "/logs"):
			once.Do(func() { _, _ = w.Write(stream) })
		}
	})
	s := newSink()
	w := newTestWatcher(f, s)
	defer w.Close()
	if err := w.WatchLog(proto.ContainerLogWatch{ID: ctIDA, On: true}); !errors.Is(err, ErrContainerUnknown) {
		t.Fatalf("a log watch before any list: %v", err)
	}
	w.Watch(true)
	s.wait(t, 1)
	w.Watch(false)
	if err := w.WatchLog(proto.ContainerLogWatch{ID: "cccccccccccc", On: true}); !errors.Is(err, ErrContainerUnknown) {
		t.Fatalf("a log watch on an unlisted id: %v", err)
	}
	if err := w.WatchLog(proto.ContainerLogWatch{ID: ctIDA + "/x", On: true}); err == nil {
		t.Fatal("a log watch on a bad id")
	}
	if err := w.WatchLog(proto.ContainerLogWatch{ID: ctIDA, On: true}); err != nil {
		t.Fatal(err)
	}
	var got []byte
	var seq int64
	deadline := time.After(10 * time.Second)
	for len(got) < 6+len(big) {
		select {
		case <-s.got:
		case <-deadline:
			t.Fatalf("%d log bytes", len(got))
		}
		got, seq = nil, 0
		for _, m := range s.all()[1:] {
			l := m.(proto.ContainerLog)
			if l.ID != ctIDA || l.Sequence != seq || len(l.Data) > proto.ContainerLogBytes {
				t.Fatalf("chunk %q %d of %d bytes", l.ID, l.Sequence, len(l.Data))
			}
			if err := l.Validate(); err != nil {
				t.Fatal(err)
			}
			seq++
			got = append(got, l.Data...)
		}
	}
	if !bytes.Equal(got, append([]byte("hello\n"), big...)) {
		t.Fatal("the log bytes changed on the way")
	}
	if err := w.WatchLog(proto.ContainerLogWatch{ID: ctIDA, On: false}); err != nil {
		t.Fatal(err)
	}
}

func TestContainerLogWatchLimit(t *testing.T) {
	var list []map[string]any
	for i := range ContainerLogWatches + 1 {
		list = append(list, entry(fmt.Sprintf("%012x", 0xe00000+i), "x", "running"))
	}
	f := startFakePodman(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/libpod/containers/json") {
			_, _ = w.Write(listJSON(list...))
			return
		}
		<-r.Context().Done()
	})
	s := newSink()
	w := newTestWatcher(f, s)
	defer w.Close()
	w.Watch(true)
	s.wait(t, 1)
	for i := range ContainerLogWatches {
		if err := w.WatchLog(proto.ContainerLogWatch{ID: list[i]["Id"].(string), On: true}); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.WatchLog(proto.ContainerLogWatch{ID: list[ContainerLogWatches]["Id"].(string), On: true}); !errors.Is(err, ErrContainerLogLimit) {
		t.Fatalf("one log watch over the limit: %v", err)
	}
}

func TestLogDemuxRefusesBadHeader(t *testing.T) {
	d := &logDemux{r: bytes.NewReader([]byte{9, 0, 0, 0, 0, 0, 0, 1, 'x'})}
	if _, err := io.ReadAll(d); err == nil {
		t.Fatal("read a frame with a bad header")
	}
	// A length far past the stream is never allocated: the read just ends.
	d = &logDemux{r: bytes.NewReader([]byte{1, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 'x'})}
	if b, err := io.ReadAll(d); err != nil || string(b) != "x" {
		t.Fatalf("%q, %v", b, err)
	}
}

// TestContainersWaitWhenNotTaken: a list that is not taken is not the last
// list (no action on its ids) and is offered again; a log chunk waits.
func TestContainersWaitWhenNotTaken(t *testing.T) {
	f := startFakePodman(t, func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(listJSON(entry(ctIDA, "web", "running")))
	})
	s := newSink()
	s.refuse = true
	w := newTestWatcher(f, s)
	defer w.Close()
	w.Watch(true)
	time.Sleep(200 * time.Millisecond)
	if err := w.Act(context.Background(), proto.ContainerAction{ID: ctIDA, Action: "stop"}); !errors.Is(err, ErrContainerUnknown) {
		t.Fatalf("acted on a list that was not taken: %v", err)
	}
	s.mu.Lock()
	s.refuse = false
	s.mu.Unlock()
	s.wait(t, 1)
}
