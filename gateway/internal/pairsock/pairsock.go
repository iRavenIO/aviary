// Package pairsock connects the parts of the keeper pod over named Unix
// sockets.
//
// Containers do not inherit descriptors from each other, so each pair of
// parts that may talk has a folder of its own, a volume mounted into those
// two containers and no other:
//
//	<base>/keeper-netstack/sock/{control,records,frames}
//	<base>/keeper-proxy/sock/{control,records}
//	<base>/keeper-injector/sock/{control,records}
//	<base>/netstack-proxy/sock/streams
//	<base>/proxy-injector/sock/streams
//	<base>/injector-line/sock/streams
//
// Of a pair, the part further from the program listens. It makes the folder
// "sock" with its own user as the owner, and opens it to the other part only
// when every socket in it is ready. Each socket takes one connection and is
// then removed. Both sides ask the kernel which user is at the other end.
package pairsock

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"time"
)

// Party is one part of the keeper pod.
type Party string

// The parts of the keeper pod, from the one nearest to the program.
const (
	Netstack Party = "netstack"
	Proxy    Party = "proxy"
	Injector Party = "injector"
	Keeper   Party = "keeper"
	// Line is there only in a run that may ask the Mac of its person.
	Line Party = "line"
)

// The names of the sockets.
const (
	Control = "control" // control messages from the keeper
	Records = "records" // records to the keeper
	Frames  = "frames"  // one Ethernet frame per message
	Streams = "streams" // streams handed over with their descriptor
)

// Modes. A volume of a pod belongs to root and no group is common to just two
// containers, so the modes cannot name the other part. What keeps a third
// part out is that the folder is not mounted for it, and the check of the
// peer's user.
const (
	closedFolder fs.FileMode = 0o700 // while the sockets are made
	openFolder   fs.FileMode = 0o711 // only the owner can add, remove or list
	socketMode   fs.FileMode = 0o666 // connecting needs the right to write
	sockFolder               = "sock"
)

// retryEvery is how often a part looks for a socket that is not there yet.
const retryEvery = 50 * time.Millisecond

// Refusals. Each ends the start.
var (
	ErrOwner   = errors.New("wrong owner")
	ErrLink    = errors.New("is a link")
	ErrType    = errors.New("wrong kind of file")
	ErrMode    = errors.New("wrong mode")
	ErrExists  = errors.New("was there before the start")
	ErrTaken   = errors.New("already used by another peer")
	ErrPeer    = errors.New("the peer runs as another user")
	ErrForeign = errors.New("a folder that is not this part's")
	ErrUser    = errors.New("this part runs as another user than it was told")
)

type socket struct {
	name string
	// packet keeps message boundaries: SOCK_SEQPACKET, which Linux has and
	// macOS has not.
	packet bool
}

type pair struct {
	folder              string
	listener, connector Party
	sockets             []socket
}

var pairs = []pair{
	{"keeper-netstack", Keeper, Netstack, []socket{{name: Control}, {name: Records}, {name: Frames, packet: true}}},
	{"keeper-proxy", Keeper, Proxy, []socket{{name: Control}, {name: Records}}},
	{"keeper-injector", Keeper, Injector, []socket{{name: Control}, {name: Records}}},
	{"keeper-line", Keeper, Line, []socket{{name: Control}, {name: Records}, {name: Streams}}},
	{"netstack-proxy", Proxy, Netstack, []socket{{name: Streams}}},
	{"proxy-injector", Injector, Proxy, []socket{{name: Streams}}},
	{"injector-line", Injector, Line, []socket{{name: Streams}}},
}

func (p pair) other(self Party) Party {
	if p.listener == self {
		return p.connector
	}
	return p.listener
}

func pairsOf(self Party, without ...Party) []pair {
	var own []pair
	for _, p := range pairs {
		if slices.Contains(without, p.other(self)) {
			continue
		}
		if p.listener == self || p.connector == self {
			own = append(own, p)
		}
	}
	return own
}

// Peers returns the parts self may talk to.
func Peers(self Party) []Party {
	var out []Party
	for _, p := range pairsOf(self) {
		out = append(out, p.other(self))
	}
	return out
}

// Config says which part opens its sockets, and the user of each part.
type Config struct {
	Base string
	Self Party
	// UIDs holds the user of Self and of every part in Peers(Self). Line may be missing at the keeper and at the injector.
	UIDs map[Party]uint32
}

type key struct {
	peer Party
	name string
}

// Set holds the open connections of one part.
type Set struct {
	conns map[key]*net.UnixConn
}

// Take gives the connection called name with peer to the caller, who closes
// it. It returns nil for a connection the part does not have.
func (s *Set) Take(peer Party, name string) *net.UnixConn {
	k := key{peer, name}
	c := s.conns[k]
	delete(s.conns, k)
	return c
}

// Close closes every connection that was not taken.
func (s *Set) Close() {
	for k, c := range s.conns {
		_ = c.Close()
		delete(s.conns, k)
	}
}

// Open opens every socket of cfg.Self and returns when each has its one
// peer. It waits for parts that have not started, until ctx ends. It reads
// nothing from any connection.
func Open(ctx context.Context, cfg Config) (_ *Set, err error) {
	var without []Party
	if _, there := cfg.UIDs[Line]; !there && (cfg.Self == Keeper || cfg.Self == Injector) {
		without = append(without, Line)
	}
	own := pairsOf(cfg.Self, without...)
	if len(own) == 0 {
		return nil, fmt.Errorf("unknown part %q", cfg.Self)
	}
	for _, p := range append(Peers(cfg.Self), cfg.Self) {
		if slices.Contains(without, p) {
			continue
		}
		if _, ok := cfg.UIDs[p]; !ok {
			return nil, fmt.Errorf("no user given for %s", p)
		}
	}
	if uint32(os.Geteuid()) != cfg.UIDs[cfg.Self] {
		return nil, ErrUser
	}
	if err := checkBase(cfg.Base, own); err != nil {
		return nil, err
	}

	set := &Set{conns: map[key]*net.UnixConn{}}
	var listeners []*listener
	defer func() {
		for _, l := range listeners {
			_ = l.ln.Close()
		}
		if err != nil {
			set.Close()
		}
	}()
	// Every listener first, then every connection, then every accept: a
	// connection succeeds before it is accepted, so no order of starting
	// makes two parts wait for each other.
	for _, p := range own {
		if p.listener != cfg.Self {
			continue
		}
		ls, err := listen(cfg, p)
		listeners = append(listeners, ls...)
		if err != nil {
			return nil, err
		}
	}
	for _, p := range own {
		if p.connector != cfg.Self {
			continue
		}
		if err := connect(ctx, cfg, p, set); err != nil {
			return nil, err
		}
	}
	for _, l := range listeners {
		c, err := l.accept(ctx)
		if err != nil {
			return nil, err
		}
		set.conns[l.key] = c
	}
	return set, nil
}

// checkBase refuses a base that holds anything but the folders of own: a
// container that was given a folder of two other parts does not start.
func checkBase(base string, own []pair) error {
	entries, err := os.ReadDir(base)
	if err != nil {
		return err
	}
	for _, e := range entries {
		if !slices.ContainsFunc(own, func(p pair) bool { return p.folder == e.Name() }) {
			return fmt.Errorf("%s: %w", filepath.Join(base, e.Name()), ErrForeign)
		}
	}
	return nil
}

// lstat returns the mode and owner of path itself, never of a link's target.
func lstat(path string) (fs.FileInfo, uint32, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return nil, 0, err
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return nil, 0, fmt.Errorf("%s: no owner", path)
	}
	if fi.Mode()&fs.ModeSymlink != 0 {
		return nil, 0, fmt.Errorf("%s: %w", path, ErrLink)
	}
	return fi, st.Uid, nil
}

// checkMount checks a pair's own folder, the mounted volume. The cluster
// makes it, so root owns it; the listening part may own it too.
func checkMount(path string, listener uint32) error {
	fi, uid, err := lstat(path)
	if err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("%s: %w", path, ErrType)
	}
	if uid != 0 && uid != listener {
		return fmt.Errorf("%s: %w", path, ErrOwner)
	}
	return nil
}

type listener struct {
	key  key
	ln   *net.UnixListener
	path string
	peer uint32
}

func listen(cfg Config, p pair) ([]*listener, error) {
	self := cfg.UIDs[cfg.Self]
	mount := filepath.Join(cfg.Base, p.folder)
	if err := checkMount(mount, self); err != nil {
		return nil, err
	}
	folder := filepath.Join(mount, sockFolder)
	// Nothing left by an earlier start is used or removed: a part that
	// starts twice in one pod has lost its state, and the run ends.
	if err := os.Mkdir(folder, closedFolder); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return nil, fmt.Errorf("%s: %w", folder, ErrExists)
		}
		return nil, err
	}
	made, _, err := lstat(folder)
	if err != nil {
		return nil, err
	}
	var out []*listener
	for _, s := range p.sockets {
		path := filepath.Join(folder, s.name)
		network := "unix"
		if s.packet {
			network = "unixpacket"
		}
		ln, err := net.ListenUnix(network, &net.UnixAddr{Name: path, Net: network})
		if err != nil {
			return out, err
		}
		out = append(out, &listener{
			key: key{p.connector, s.name}, ln: ln, path: path, peer: cfg.UIDs[p.connector],
		})
		if err := os.Chmod(path, socketMode); err != nil {
			return out, err
		}
	}
	// The mount can be written by the other part. If it moved the folder
	// away meanwhile, the sockets are not where they should be.
	now, uid, err := lstat(folder)
	if err != nil {
		return out, err
	}
	if uid != self || !os.SameFile(made, now) {
		return out, fmt.Errorf("%s: %w", folder, ErrOwner)
	}
	return out, os.Chmod(folder, openFolder)
}

// accept takes the one connection and then removes the socket. Whoever
// connected later, or tries to, is refused by the kernel.
func (l *listener) accept(ctx context.Context) (*net.UnixConn, error) {
	stop := context.AfterFunc(ctx, func() { _ = l.ln.SetDeadline(time.Unix(1, 0)) })
	defer stop()
	c, err := l.ln.AcceptUnix()
	if err != nil {
		if ctx.Err() != nil {
			return nil, fmt.Errorf("%s: no peer: %w", l.path, ctx.Err())
		}
		return nil, err
	}
	_ = l.ln.Close()
	if err := checkPeer(c, l.peer); err != nil {
		_ = c.Close()
		return nil, fmt.Errorf("%s: %w", l.path, err)
	}
	return c, nil
}

// errNotReady says that the other part has not opened its folder yet.
var errNotReady = errors.New("not ready")

func connect(ctx context.Context, cfg Config, p pair, set *Set) error {
	peer := cfg.UIDs[p.listener]
	mount := filepath.Join(cfg.Base, p.folder)
	if err := checkMount(mount, peer); err != nil {
		return err
	}
	folder := filepath.Join(mount, sockFolder)
	tick := time.NewTicker(retryEvery)
	defer tick.Stop()
	for {
		err := checkFolder(folder, peer)
		if err == nil {
			break
		}
		if !errors.Is(err, errNotReady) {
			return err
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("%s: no peer: %w", folder, ctx.Err())
		case <-tick.C:
		}
	}
	// The folder is open, so every socket is there. One that is not has had
	// its peer.
	for _, s := range p.sockets {
		path := filepath.Join(folder, s.name)
		c, err := dial(path, s.packet, peer)
		if err != nil {
			return err
		}
		set.conns[key{p.listener, s.name}] = c
	}
	return nil
}

func checkFolder(folder string, peer uint32) error {
	fi, uid, err := lstat(folder)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return errNotReady
	case err != nil:
		return err
	case !fi.IsDir():
		return fmt.Errorf("%s: %w", folder, ErrType)
	case uid != peer:
		return fmt.Errorf("%s: %w", folder, ErrOwner)
	case fi.Mode().Perm() == closedFolder:
		return errNotReady
	case fi.Mode().Perm() != openFolder:
		return fmt.Errorf("%s: %w", folder, ErrMode)
	}
	return nil
}

func dial(path string, packet bool, peer uint32) (*net.UnixConn, error) {
	fi, uid, err := lstat(path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return nil, fmt.Errorf("%s: %w", path, ErrTaken)
	case err != nil:
		return nil, err
	case fi.Mode().Type() != fs.ModeSocket:
		return nil, fmt.Errorf("%s: %w", path, ErrType)
	case uid != peer:
		return nil, fmt.Errorf("%s: %w", path, ErrOwner)
	case fi.Mode().Perm() != socketMode:
		return nil, fmt.Errorf("%s: %w", path, ErrMode)
	}
	network := "unix"
	if packet {
		network = "unixpacket"
	}
	c, err := net.DialUnix(network, nil, &net.UnixAddr{Name: path, Net: network})
	if err != nil {
		if errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, fs.ErrNotExist) {
			return nil, fmt.Errorf("%s: %w", path, ErrTaken)
		}
		return nil, err
	}
	// The path was only looked at. This is what counts: the user the kernel
	// noted when the other end began to listen.
	if err := checkPeer(c, peer); err != nil {
		_ = c.Close()
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return c, nil
}

// checkPeer asks the kernel for the user at the other end of c.
func checkPeer(c *net.UnixConn, want uint32) error {
	raw, err := c.SyscallConn()
	if err != nil {
		return err
	}
	var uid uint32
	var peerErr error
	if err := raw.Control(func(fd uintptr) { uid, peerErr = peerUID(int(fd)) }); err != nil {
		return err
	}
	if peerErr != nil {
		return fmt.Errorf("the kernel does not name the peer: %w", peerErr)
	}
	if uid != want {
		return fmt.Errorf("%w: %d, not %d", ErrPeer, uid, want)
	}
	return nil
}
