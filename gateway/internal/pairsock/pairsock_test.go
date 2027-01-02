package pairsock

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// base makes a short folder (a socket's path has at most 104 bytes on a Mac)
// with the folders of the named pairs.
func base(t *testing.T, folders ...string) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "avp")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	for _, f := range folders {
		if err := os.Mkdir(filepath.Join(dir, f), 0o777); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func me() uint32 { return uint32(os.Geteuid()) }

func config(dir string, self Party) Config {
	c := Config{Base: dir, Self: self, UIDs: map[Party]uint32{self: me()}}
	for _, p := range Peers(self) {
		c.UIDs[p] = me()
	}
	return c
}

func short(t *testing.T, d time.Duration) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	t.Cleanup(cancel)
	return ctx
}

// opened runs both ends of one pair in this process.
func opened(t *testing.T, dir string, p pair, change func(listen, connect *Config)) (lset, cset *Set, lerr, cerr error) {
	t.Helper()
	lc, cc := config(dir, p.listener), config(dir, p.connector)
	if change != nil {
		change(&lc, &cc)
	}
	ctx := short(t, 5*time.Second)
	lset, cset = &Set{conns: map[key]*net.UnixConn{}}, &Set{conns: map[key]*net.UnixConn{}}
	t.Cleanup(func() { lset.Close(); cset.Close() })
	done := make(chan struct{})
	go func() {
		defer close(done)
		var ls []*listener
		ls, lerr = listen(lc, p)
		for _, l := range ls {
			if lerr == nil {
				var c *net.UnixConn
				if c, lerr = l.accept(ctx); lerr == nil {
					lset.conns[l.key] = c
				}
			}
			_ = l.ln.Close()
		}
	}()
	cerr = connect(ctx, cc, p, cset)
	<-done
	return
}

var streamsPair = pairs[5] // proxy-injector

func TestOnePeerTalks(t *testing.T) {
	dir := base(t, streamsPair.folder)
	l, c, lerr, cerr := opened(t, dir, streamsPair, nil)
	if lerr != nil || cerr != nil {
		t.Fatal(lerr, cerr)
	}
	in, out := l.Take(Proxy, Streams), c.Take(Injector, Streams)
	defer func() { _, _ = in.Close(), out.Close() }()
	if _, err := out.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 1)
	if _, err := in.Read(b); err != nil || b[0] != 'x' {
		t.Fatal(b, err)
	}
	// A second peer comes too late, and so does a second start.
	path := filepath.Join(dir, streamsPair.folder, sockFolder, Streams)
	if c, err := net.Dial("unix", path); err == nil {
		_ = c.Close()
		t.Fatal("a second peer was let in")
	}
	if err := connect(short(t, time.Second), config(dir, Proxy), streamsPair, c); !errors.Is(err, ErrTaken) {
		t.Fatalf("second peer: %v", err)
	}
	if _, err := listen(config(dir, Injector), streamsPair); !errors.Is(err, ErrExists) {
		t.Fatalf("second start: %v", err)
	}
}

// TestSecondPeerInTheQueue: a peer that connected before the first was
// accepted is cut off.
func TestSecondPeerInTheQueue(t *testing.T) {
	dir := base(t, streamsPair.folder)
	ls, err := listen(config(dir, Injector), streamsPair)
	if err != nil {
		t.Fatal(err)
	}
	var peers [2]net.Conn
	for i := range peers {
		if peers[i], err = net.Dial("unix", ls[0].path); err != nil {
			t.Fatal(err)
		}
		defer func() { _ = peers[i].Close() }()
	}
	c, err := ls[0].accept(short(t, 5*time.Second))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	_ = peers[1].SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := peers[1].Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the second peer is still connected: %v", err)
	}
}

// TestPeerOfAnotherUser: the kernel names this process's user, and the other
// side expects another one. Without checkPeer both would be let in.
func TestPeerOfAnotherUser(t *testing.T) {
	dir := base(t, streamsPair.folder)
	_, _, lerr, _ := opened(t, dir, streamsPair, func(l, _ *Config) { l.UIDs[Proxy] = me() + 1 })
	if !errors.Is(lerr, ErrPeer) {
		t.Fatalf("listener: %v", lerr)
	}

	dir = base(t)
	path := filepath.Join(dir, "s")
	ln, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	c, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close() }()
	if err := checkPeer(c, me()); err != nil {
		t.Fatal(err)
	}
	if err := checkPeer(c, me()+1); !errors.Is(err, ErrPeer) {
		t.Fatalf("connector: %v", err)
	}
}

func TestConnectorRefuses(t *testing.T) {
	for _, tc := range []struct {
		name string
		make func(t *testing.T, mount, sock string)
		uid  uint32
		want error
	}{
		{"wrong owner of the folder", func(t *testing.T, _, sock string) { mkdir(t, sock, openFolder) }, me() + 1, ErrOwner},
		{"folder is a link", func(t *testing.T, mount, sock string) {
			mkdir(t, filepath.Join(mount, "real"), openFolder)
			link(t, "real", sock)
		}, me(), ErrLink},
		{"folder is a file", func(t *testing.T, _, sock string) { file(t, sock) }, me(), ErrType},
		{"others may write in the folder", func(t *testing.T, _, sock string) { mkdir(t, sock, 0o777) }, me(), ErrMode},
		{"socket is a link", func(t *testing.T, mount, sock string) {
			mkdir(t, sock, openFolder)
			ln, err := net.Listen("unix", filepath.Join(mount, "other"))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = ln.Close() })
			link(t, "../other", filepath.Join(sock, Streams))
		}, me(), ErrLink},
		{"socket is a file", func(t *testing.T, _, sock string) {
			mkdir(t, sock, openFolder)
			file(t, filepath.Join(sock, Streams))
		}, me(), ErrType},
		{"socket is missing", func(t *testing.T, _, sock string) { mkdir(t, sock, openFolder) }, me(), ErrTaken},
		{"not ready", func(t *testing.T, _, sock string) { mkdir(t, sock, closedFolder) }, me(), context.DeadlineExceeded},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := base(t, streamsPair.folder)
			mount := filepath.Join(dir, streamsPair.folder)
			sock := filepath.Join(mount, sockFolder)
			tc.make(t, mount, sock)
			set := &Set{conns: map[key]*net.UnixConn{}}
			defer set.Close()
			var err error
			if tc.want == ErrOwner {
				// The mount has the same owner here, so ask for the folder alone.
				err = checkFolder(sock, tc.uid)
			} else {
				err = connect(short(t, 300*time.Millisecond), config(dir, Proxy), streamsPair, set)
			}
			if !errors.Is(err, tc.want) || len(set.conns) != 0 {
				t.Fatalf("got %v, want %v", err, tc.want)
			}
		})
	}
}

func TestListenerRefuses(t *testing.T) {
	for name, prepare := range map[string]func(t *testing.T, sock string){
		"a folder":        func(t *testing.T, sock string) { mkdir(t, sock, openFolder) },
		"a link":          func(t *testing.T, sock string) { link(t, "/tmp", sock) },
		"a dangling link": func(t *testing.T, sock string) { link(t, "nowhere", sock) },
	} {
		dir := base(t, streamsPair.folder)
		prepare(t, filepath.Join(dir, streamsPair.folder, sockFolder))
		if _, err := listen(config(dir, Injector), streamsPair); !errors.Is(err, ErrExists) {
			t.Errorf("%s was there before: %v", name, err)
		}
	}
	dir := base(t, "real")
	link(t, "real", filepath.Join(dir, streamsPair.folder))
	if _, err := listen(config(dir, Injector), streamsPair); !errors.Is(err, ErrLink) {
		t.Errorf("the pair's folder is a link: %v", err)
	}
	if me() != 0 {
		if err := checkMount(base(t), me()+1); !errors.Is(err, ErrOwner) {
			t.Errorf("wrong owner of the pair's folder: %v", err)
		}
	}
}

func TestOpenRefuses(t *testing.T) {
	// av-netstack was given the folder of av-proxy and av-injector.
	dir := base(t, "keeper-netstack", "netstack-proxy", "proxy-injector")
	if _, err := Open(short(t, time.Second), config(dir, Netstack)); !errors.Is(err, ErrForeign) {
		t.Errorf("foreign folder: %v", err)
	}
	cfg := config(base(t, "keeper-netstack", "netstack-proxy"), Netstack)
	cfg.UIDs[Netstack]++
	if _, err := Open(short(t, time.Second), cfg); !errors.Is(err, ErrUser) {
		t.Errorf("wrong user: %v", err)
	}
	if _, err := Open(short(t, 200*time.Millisecond), config(base(t, "keeper-netstack", "netstack-proxy"), Netstack)); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("nobody there: %v", err)
	}
	if _, err := Open(short(t, time.Second), config(base(t), Netstack)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("no folder: %v", err)
	}
}

// TestNetstackAndInjectorHaveNoPair is the rule the folders carry.
func TestNetstackAndInjectorHaveNoPair(t *testing.T) {
	for _, p := range Peers(Netstack) {
		if p == Injector {
			t.Fatal("av-netstack can speak to av-injector")
		}
	}
}

func mkdir(t *testing.T, path string, mode os.FileMode) {
	t.Helper()
	if err := errors.Join(os.Mkdir(path, 0o700), os.Chmod(path, mode)); err != nil {
		t.Fatal(err)
	}
}

func link(t *testing.T, to, path string) {
	t.Helper()
	if err := os.Symlink(to, path); err != nil {
		t.Fatal(err)
	}
}

func file(t *testing.T, path string) {
	t.Helper()
	if err := os.WriteFile(path, nil, 0o666); err != nil {
		t.Fatal(err)
	}
}
