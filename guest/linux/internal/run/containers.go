package run

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The containers of the run's VM (next version plan, task K4). The guest
// agent, which runs as root, reads the agent user's rootless Podman (spike
// SK-1: /run/user/<uid>/podman/podman.sock, a Docker-compatible API) and
// sends what it finds to the host while the host watches.
//
// Everything Podman answers is the agent's, so it is untrusted: the agent may
// run a server of its own in place of Podman. The watcher therefore
//   - connects only to <RunUserDir>/<uid>/podman/podman.sock, and only when
//     that folder, the podman folder in it and the socket are what Lstat says
//     they are (folders and a socket, no symlink) and owned by the agent's
//     uid;
//   - checks after the connect that the process at the other end runs as the
//     agent's uid (SO_PEERCRED), so a socket swapped for a symlink between the
//     check and the connect cannot point root at a socket of another user;
//   - never follows an HTTP redirect and uses no proxy;
//   - puts only an id of proto.IsContainerID into a request path, and acts
//     only on an id of the last list it sent;
//   - cleans every text with proto.CleanContainerText and bounds every read.

const (
	// DefaultContainerInterval is how often the list is read while watched.
	DefaultContainerInterval = 2 * time.Second
	// DefaultRunUserDir holds the runtime folders of the users.
	DefaultRunUserDir = "/run/user"
	// ContainerListBytes bounds Podman's answer to the list. Spec is silent:
	// 1 MiB, which holds far more than ContainerRows real rows (review N-5).
	ContainerListBytes = 1 << 20
	// containerInspectBytes bounds Podman's answer to an inspect.
	containerInspectBytes = 1 << 20
	// ContainerLogWatches is the most logs followed at once. Spec is silent: 4.
	ContainerLogWatches = 4
	// ContainerLogWindowBytes is the most log bytes sent per container in one
	// Interval, so a flooding container cannot fill the control
	// channel. Spec is silent: 256 KiB.
	ContainerLogWindowBytes = 256 * 1024
	// containerLogEvery is the least time between two console lines of one
	// watch about a failing read.
	containerLogEvery = time.Minute
	// containerRequestWait bounds a list or an inspect.
	containerRequestWait = 5 * time.Second
	// ContainerActionWait bounds an action; stop waits up to 10 seconds in
	// Podman before it kills.
	ContainerActionWait = 30 * time.Second
	// The Compose project labels of docker compose and podman-compose.
	composeProjectLabel = "com.docker.compose.project"
	podmanComposeLabel  = "io.podman.compose.project"
)

// ContainerConfig sets up a ContainerWatcher.
type ContainerConfig struct {
	// UID is the agent's user. Its Podman socket is the only one read.
	UID int
	// RunUserDir is DefaultRunUserDir when empty (tests use a temporary one).
	RunUserDir string
	// Send puts one containers or containerLog message on the control channel.
	// False means it was not taken now (the host has not read enough of what
	// was sent): a list is tried again at the next read, a log chunk after
	// Interval, so a flood waits in Podman, not in the guest.
	Send func(proto.GuestControl) bool
	// Interval is DefaultContainerInterval when zero.
	Interval time.Duration
	// Log is a no-op when nil.
	Log func(format string, args ...any)
	// PeerUID is socketPeerUID when nil (tests inject a liar).
	PeerUID func(*net.UnixConn) (int, error)
}

// ContainerWatcher reads the agent's Podman for the host.
type ContainerWatcher struct {
	cfg    ContainerConfig
	client *http.Client
	ctx    context.Context
	cancel context.CancelFunc
	kick   chan struct{}

	mu      sync.Mutex
	watch   context.CancelFunc
	logs    map[string]context.CancelFunc
	last    []proto.ContainerRow
	sent    bool
	lastErr string
	// lastErrAt is when lastErr was logged.
	lastErrAt time.Time
	group     sync.WaitGroup
	closed    bool
}

// Errors of ContainerWatcher.
var (
	ErrContainerUnknown  = errors.New("run: the container is not in the last list sent")
	ErrContainerSocket   = errors.New("run: the Podman socket is not the agent's")
	ErrContainerLogLimit = errors.New("run: too many container logs are followed")
	ErrContainerClosed   = errors.New("run: the container watcher is closed")
)

// NewContainerWatcher makes a watcher; it reads nothing until Watch.
func NewContainerWatcher(cfg ContainerConfig) *ContainerWatcher {
	if cfg.RunUserDir == "" {
		cfg.RunUserDir = DefaultRunUserDir
	}
	if cfg.Interval <= 0 {
		cfg.Interval = DefaultContainerInterval
	}
	if cfg.Log == nil {
		cfg.Log = func(string, ...any) {}
	}
	if cfg.PeerUID == nil {
		cfg.PeerUID = socketPeerUID
	}
	if cfg.Send == nil {
		cfg.Send = func(proto.GuestControl) bool { return true }
	}
	w := &ContainerWatcher{cfg: cfg, kick: make(chan struct{}, 1), logs: map[string]context.CancelFunc{}}
	w.ctx, w.cancel = context.WithCancel(context.Background())
	w.client = &http.Client{
		Transport: &http.Transport{
			Proxy:                  nil,
			DialContext:            w.dial,
			DisableKeepAlives:      true,
			MaxResponseHeaderBytes: 64 * 1024,
			ResponseHeaderTimeout:  ContainerActionWait,
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return w
}

// SocketPath is the one socket the watcher connects to.
func (w *ContainerWatcher) SocketPath() string {
	return filepath.Join(w.cfg.RunUserDir, strconv.Itoa(w.cfg.UID), "podman", "podman.sock")
}

// dial connects to SocketPath whatever address the HTTP client asks for,
// after the ownership checks, and checks the peer's uid after the connect.
func (w *ContainerWatcher) dial(ctx context.Context, _, _ string) (net.Conn, error) {
	// Review SF-1: on Linux the path is opened once, with no symlink
	// followed, and the connect goes through that descriptor, so nothing
	// the agent swaps after the checks can redirect it.
	sock, done, err := w.openSocket()
	if err != nil {
		return nil, err
	}
	defer done()
	var d net.Dialer
	c, err := d.DialContext(ctx, "unix", sock)
	if err != nil {
		return nil, err
	}
	uc, ok := c.(*net.UnixConn)
	if !ok {
		_ = c.Close()
		return nil, ErrContainerSocket
	}
	uid, err := w.cfg.PeerUID(uc)
	if err != nil || uid != w.cfg.UID {
		_ = c.Close()
		return nil, fmt.Errorf("%w: the peer runs as uid %d (%v)", ErrContainerSocket, uid, err)
	}
	return c, nil
}

// get reads one bounded answer of Podman.
func (w *ContainerWatcher) get(ctx context.Context, path string, limit int64, into any) error {
	ctx, cancel := context.WithTimeout(ctx, containerRequestWait)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://podman"+path, nil)
	if err != nil {
		return err
	}
	resp, err := w.client.Do(req)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("run: Podman answered %d to %s", resp.StatusCode, path)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return err
	}
	if int64(len(body)) > limit {
		return fmt.Errorf("run: Podman's answer to %s is more than %d bytes", path, limit)
	}
	return json.Unmarshal(body, into)
}

// podmanContainer is one entry of libpod's list. Every field is the agent's.
type podmanContainer struct {
	ID        string            `json:"Id"`
	Names     []string          `json:"Names"`
	Image     string            `json:"Image"`
	State     string            `json:"State"`
	ExitCode  int64             `json:"ExitCode"`
	StartedAt int64             `json:"StartedAt"`
	Labels    map[string]string `json:"Labels"`
	Ports     []struct {
		HostIP        string `json:"host_ip"`
		ContainerPort uint32 `json:"container_port"`
		HostPort      uint32 `json:"host_port"`
		Range         uint32 `json:"range"`
		Protocol      string `json:"protocol"`
	} `json:"Ports"`
}

// List reads the containers of the agent's Podman and makes the rows a
// containers message may carry: rows with an id that is not a container id
// are dropped, the rest cut to proto.ContainerRows, every text cleaned.
func (w *ContainerWatcher) List(ctx context.Context) ([]proto.ContainerRow, error) {
	var list []podmanContainer
	if err := w.get(ctx, "/v4.0.0/libpod/containers/json?all=true", ContainerListBytes, &list); err != nil {
		return nil, err
	}
	rows := []proto.ContainerRow{}
	seen := map[string]bool{}
	for _, c := range list {
		if len(rows) == proto.ContainerRows {
			break
		}
		// Review N-1: a hostile list may repeat an id; the first one counts.
		if !proto.IsContainerID(c.ID) || seen[c.ID] {
			continue
		}
		seen[c.ID] = true
		rows = append(rows, containerRow(c))
	}
	return rows, nil
}

func containerRow(c podmanContainer) proto.ContainerRow {
	name := ""
	if len(c.Names) > 0 {
		name = strings.TrimPrefix(c.Names[0], "/")
	}
	project := c.Labels[composeProjectLabel]
	if project == "" {
		project = c.Labels[podmanComposeLabel]
	}
	ports := make([]string, 0, len(c.Ports))
	for i, p := range c.Ports {
		if i == 16 {
			break // the text is cut at proto.ContainerTextBytes anyway
		}
		s := fmt.Sprintf("%d/%s", p.ContainerPort, p.Protocol)
		if p.HostPort != 0 {
			host := p.HostIP
			if host == "" {
				host = "0.0.0.0"
			}
			s = fmt.Sprintf("%s:%d->%s", host, p.HostPort, s)
		}
		ports = append(ports, s)
	}
	exit := c.ExitCode
	if exit < proto.ContainerExitCodeMin || exit > proto.ContainerExitCodeMax {
		exit = proto.ContainerExitCodeMin
	}
	started := c.StartedAt
	if started < 0 || started > proto.MaxSafeInteger {
		started = 0
	}
	return proto.ContainerRow{
		ID:        c.ID,
		Name:      proto.CleanContainerText(name),
		Image:     proto.CleanContainerText(c.Image),
		Ports:     proto.CleanContainerText(strings.Join(ports, ", ")),
		Project:   proto.CleanContainerText(project),
		State:     containerState(c.State),
		ExitCode:  exit,
		StartedAt: started,
	}
}

// containerState maps a Podman state to one of proto.ContainerStates. Spec
// is silent: a paused, restarting or stopping container still has its
// processes, so it counts as running; a container that was made but never
// started counts as created; anything else, unknown words among them, as
// exited.
func containerState(s string) string {
	switch s {
	case "running", "paused", "restarting", "stopping":
		return "running"
	case "created", "configured", "initialized":
		return "created"
	default:
		return "exited"
	}
}

// Watch starts (on) or stops reading the list every Interval. While watched,
// a containers message goes out at the start and whenever the list changes.
func (w *ContainerWatcher) Watch(on bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return
	}
	if !on {
		if w.watch != nil {
			w.watch()
			w.watch = nil
		}
		return
	}
	if w.watch != nil {
		return
	}
	ctx, cancel := context.WithCancel(w.ctx)
	w.watch = cancel
	w.sent = false
	w.group.Add(1)
	go func() {
		defer w.group.Done()
		w.poll(ctx)
	}()
}

func (w *ContainerWatcher) poll(ctx context.Context) {
	t := time.NewTicker(w.cfg.Interval)
	defer t.Stop()
	for {
		rows, err := w.List(ctx)
		if ctx.Err() != nil {
			return
		}
		w.publish(rows, err)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-w.kick:
		}
	}
}

// publish sends rows when they differ from the last list sent, or when none
// was sent since Watch. A read error is logged once until it changes.
func (w *ContainerWatcher) publish(rows []proto.ContainerRow, err error) {
	w.mu.Lock()
	if err != nil {
		msg := err.Error()
		// Review N-3: one line per new error text, at most one a minute.
		if msg != w.lastErr && time.Since(w.lastErrAt) >= containerLogEvery {
			w.lastErr, w.lastErrAt = msg, time.Now()
			w.mu.Unlock()
			w.cfg.Log("containers: %v", err)
			return
		}
		w.mu.Unlock()
		return
	}
	w.lastErr = ""
	if w.sent && slices.Equal(rows, w.last) {
		w.mu.Unlock()
		return
	}
	m := proto.Containers{Rows: rows}
	if verr := m.Validate(); verr != nil {
		w.mu.Unlock()
		w.cfg.Log("containers: a list that does not validate: %v", verr)
		return
	}
	w.mu.Unlock()
	// The list counts as sent, for Act and WatchLog, only once it is taken.
	// publish runs in the one poll goroutine, so no other list comes between.
	if !w.cfg.Send(m) {
		return
	}
	w.mu.Lock()
	w.last, w.sent = rows, true
	w.mu.Unlock()
}

// known reports whether id is in the last list sent.
func (w *ContainerWatcher) known(id string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return proto.IsContainerID(id) && slices.ContainsFunc(w.last, func(r proto.ContainerRow) bool { return r.ID == id })
}

// Act runs one action on a container of the last list sent; any other id is
// ErrContainerUnknown and reaches no Podman.
func (w *ContainerWatcher) Act(ctx context.Context, a proto.ContainerAction) error {
	if err := a.Validate(); err != nil {
		return err
	}
	if !w.known(a.ID) {
		return ErrContainerUnknown
	}
	method, path := http.MethodPost, "/containers/"+a.ID+"/"+a.Action
	if a.Action == "remove" {
		// Spec is silent: the person asked to remove it, so a running one is
		// removed too; its volumes are kept.
		method, path = http.MethodDelete, "/containers/"+a.ID+"?force=1"
	}
	ctx, cancel := context.WithTimeout(ctx, ContainerActionWait)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, "http://podman"+path, nil)
	if err != nil {
		return err
	}
	resp, err := w.client.Do(req)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, containerInspectBytes))
	_ = resp.Body.Close()
	select {
	case w.kick <- struct{}{}:
	default:
	}
	// 304 is Podman's answer to start a running or stop a stopped container.
	if resp.StatusCode/100 != 2 && resp.StatusCode != http.StatusNotModified {
		return fmt.Errorf("run: Podman answered %d to %s %s", resp.StatusCode, a.Action, a.ID)
	}
	return nil
}

// WatchLog starts (on) or stops following the log of a container of the last
// list sent. Each chunk goes out as containerLog, at most
// proto.ContainerLogBytes, numbered from 0 per watch.
func (w *ContainerWatcher) WatchLog(m proto.ContainerLogWatch) error {
	if err := m.Validate(); err != nil {
		return err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return ErrContainerClosed
	}
	if stop, ok := w.logs[m.ID]; ok {
		if !m.On {
			stop()
			delete(w.logs, m.ID)
		}
		return nil
	}
	if !m.On {
		return nil
	}
	if !slices.ContainsFunc(w.last, func(r proto.ContainerRow) bool { return r.ID == m.ID }) {
		return ErrContainerUnknown
	}
	if len(w.logs) >= ContainerLogWatches {
		return ErrContainerLogLimit
	}
	ctx, cancel := context.WithCancel(w.ctx)
	w.logs[m.ID] = cancel
	w.group.Add(1)
	go func() {
		defer w.group.Done()
		w.follow(ctx, m.ID)
	}()
	return nil
}

// follow reads the log of id until ctx ends. When Podman ends the stream (the
// container stopped), it opens it again after Interval from that time on.
// Spec is silent: lines of the second the stream ended may come twice.
func (w *ContainerWatcher) follow(ctx context.Context, id string) {
	var seq int64
	var since int64
	window := time.Now()
	sentInWindow := 0
	send := func(b []byte) bool {
		// Review SF-2: a stopped watch sends nothing more, not even once.
		if ctx.Err() != nil {
			return false
		}
		if time.Since(window) >= w.cfg.Interval {
			window, sentInWindow = time.Now(), 0
		}
		if sentInWindow+len(b) > ContainerLogWindowBytes {
			select {
			case <-ctx.Done():
				return false
			case <-time.After(w.cfg.Interval - time.Since(window)):
			}
			window, sentInWindow = time.Now(), 0
		}
		sentInWindow += len(b)
		m := proto.ContainerLog{ID: id, Sequence: seq, Data: slices.Clone(b)}
		for !w.cfg.Send(m) {
			select {
			case <-ctx.Done():
				return false
			case <-time.After(w.cfg.Interval):
			}
		}
		seq++
		return seq <= proto.MaxSafeInteger
	}
	var lastErr string
	var lastErrAt time.Time
	for ctx.Err() == nil {
		opened := time.Now().Unix()
		err := w.readLog(ctx, id, since, send)
		// Review N-2: one line per new error text, at most one a minute.
		if err != nil && ctx.Err() == nil && err.Error() != lastErr && time.Since(lastErrAt) >= containerLogEvery {
			lastErr, lastErrAt = err.Error(), time.Now()
			w.cfg.Log("containers: log of %s: %v", id, err)
		}
		since = opened
		select {
		case <-ctx.Done():
			return
		case <-time.After(w.cfg.Interval):
		}
	}
}

func (w *ContainerWatcher) readLog(ctx context.Context, id string, since int64, send func([]byte) bool) error {
	var inspect struct {
		Config struct {
			Tty bool `json:"Tty"`
		} `json:"Config"`
	}
	if err := w.get(ctx, "/containers/"+id+"/json", containerInspectBytes, &inspect); err != nil {
		return err
	}
	path := "/containers/" + id + "/logs?stdout=1&stderr=1&follow=1"
	if since > 0 {
		path += "&since=" + strconv.FormatInt(since, 10)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://podman"+path, nil)
	if err != nil {
		return err
	}
	resp, err := w.client.Do(req)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("run: Podman answered %d to the log", resp.StatusCode)
	}
	var r io.Reader = resp.Body
	if !inspect.Config.Tty {
		r = &logDemux{r: resp.Body}
	}
	buf := make([]byte, proto.ContainerLogBytes)
	for {
		n, err := r.Read(buf)
		if n > 0 && !send(buf[:n]) {
			return nil
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

// logDemux reads the payload of Docker's multiplexed log stream: frames of an
// 8-byte header (stream, three zero bytes, a big-endian length) and that many
// bytes. A length is never allocated: the payload is read through in pieces.
type logDemux struct {
	r    io.Reader
	left uint32
}

func (d *logDemux) Read(p []byte) (int, error) {
	for d.left == 0 {
		var h [8]byte
		if _, err := io.ReadFull(d.r, h[:]); err != nil {
			if errors.Is(err, io.ErrUnexpectedEOF) {
				return 0, io.EOF
			}
			return 0, err
		}
		if h[0] > 2 || h[1] != 0 || h[2] != 0 || h[3] != 0 {
			return 0, errors.New("run: the log stream has a bad frame header")
		}
		d.left = binary.BigEndian.Uint32(h[4:])
	}
	if uint32(len(p)) > d.left {
		p = p[:d.left]
	}
	n, err := d.r.Read(p)
	d.left -= uint32(n) // #nosec G115 -- n <= len(p) <= d.left
	if errors.Is(err, io.EOF) && n > 0 {
		err = nil
	}
	return n, err
}

// Close stops every watch and waits for them.
func (w *ContainerWatcher) Close() {
	w.mu.Lock()
	w.closed = true
	w.mu.Unlock()
	w.cancel()
	w.group.Wait()
}
