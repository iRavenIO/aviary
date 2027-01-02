// Command av-injector is the credential injector and the only outbound
// dialer of one run.
//
// aviaryd starts it through the helper supervisor and passes three
// inherited descriptors, each by number:
//
//   - --proxy-fd: the Unix stream socket from av-proxy, over which av-proxy
//     hands one stream per allowed request;
//   - --control-fd: control messages from aviaryd (injector-config, start,
//     then allow-rule and stop);
//   - --record-fd: records to aviaryd (connection, alert).
//
// --run-id names the run; every request header from av-proxy must carry it.
//
// Secrets arrive in the injector-config control frame, never on the command
// line or in the environment. On a Mac they are in no file either. They stay in
// memory and are never logged.
//
// In a cluster's keeper pod it gets --pair-dir and the users of its peers in
// place of the descriptors (package podmode). There --given names a mounted
// folder with the keys of the run, and the process first turns core files off
// and marks itself as not dumpable.
//
// It writes JSON lines to standard error. It exits with status 0 after a
// stop message or SIGTERM, with 1 when a channel fails or a control frame is
// refused, and with 2 on bad flags.
package main

import (
	"errors"
	"flag"
	"fmt"
	"github.com/iRavenIO/aviary/gateway/internal/nodump"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"syscall"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
	"github.com/iRavenIO/aviary/gateway/internal/pairsock"
	"github.com/iRavenIO/aviary/gateway/internal/passfd"
	"github.com/iRavenIO/aviary/gateway/internal/podmode"
	"github.com/iRavenIO/aviary/gateway/internal/proxy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

const (
	name    = "av-injector"
	version = "0.0.0"
)

func main() {
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, sig))
}

// descriptors are the three inherited descriptors, by number.
type descriptors struct {
	proxy, control, record int
}

func (d descriptors) check() error {
	seen := map[int]string{}
	for _, f := range []struct {
		flag string
		fd   int
	}{{"--proxy-fd", d.proxy}, {"--control-fd", d.control}, {"--record-fd", d.record}} {
		if f.fd < 3 {
			return fmt.Errorf("%s must be a descriptor of 3 or above", f.flag)
		}
		if other, ok := seen[f.fd]; ok {
			return fmt.Errorf("%s and %s are the same descriptor", other, f.flag)
		}
		seen[f.fd] = f.flag
	}
	return nil
}

type options struct {
	fds     descriptors
	pod     *podmode.Options
	given   string
	agents  string
	runID   string
	version bool
}

func parse(args []string, stderr io.Writer) (options, error) {
	var o options
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	fs.IntVar(&o.fds.proxy, "proxy-fd", -1, "Unix stream socket from av-proxy")
	fs.IntVar(&o.fds.control, "control-fd", -1, "control messages from aviaryd")
	fs.IntVar(&o.fds.record, "record-fd", -1, "records to aviaryd")
	// No frame carries the run id, and the injector header
	// names one, so aviaryd passes it as a flag, as for av-proxy.
	fs.StringVar(&o.runID, "run-id", "", "the run this injector serves")
	fs.BoolVar(&o.version, "version", false, "print the name and version")
	o.pod = podmode.Register(fs, pairsock.Injector)
	fs.StringVar(&o.given, "given", "", "a folder with the values of the given slots and "+cloneFile+", the login of the run's own clone (cluster only)")
	fs.StringVar(&o.agents, "agents", "/usr/local/share/aviary/agents", "the folder of the agents' definitions, which say where a sign-in goes (cluster only)")
	if err := fs.Parse(args); err != nil {
		return o, err
	}
	if fs.NArg() != 0 {
		return o, errors.New("unexpected arguments")
	}
	if o.version {
		return o, nil
	}
	if err := o.pod.Check(fs); err != nil {
		return o, err
	}
	if !o.pod.On() {
		if err := o.fds.check(); err != nil {
			return o, err
		}
	}
	if o.given != "" && !o.pod.On() {
		return o, errors.New("--given is for a pod only")
	}
	if o.runID == "" {
		return o, errors.New("--run-id is required")
	}
	return o, nil
}

func run(args []string, stdout, stderr io.Writer, sig <-chan os.Signal) int {
	o, err := parse(args, stderr)
	if err != nil {
		_, _ = fmt.Fprintln(stderr, name+":", err)
		return 2
	}
	if o.version {
		_, _ = fmt.Fprintln(stdout, name+" "+version)
		return 0
	}
	log := slog.New(slog.NewJSONHandler(stderr, nil)).With("component", name)
	code, err := serve(o, log, sig, inject.New)
	if err != nil {
		log.Error("failed", "reason", err.Error())
	}
	return code
}

// cloneFile is the name that the operator gives the login of a private clone.
// No secret that a run names itself can have a point in its name.
const cloneFile = "files.git"

// readLogin reads name:token. Without the file there is none. The error
// names the file, never what is in it.
func readLogin(path string) ([]byte, error) {
	f, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	b, err := io.ReadAll(io.LimitReader(f, wire.MaxCredentialBytes+1))
	if err == nil && len(b) > wire.MaxCredentialBytes {
		err = errors.New(path + " is too large")
	}
	return b, err
}

// readPod reads what the injector of a keeper pod takes from files.
func readPod(dir string, cfg *inject.Config) (err error) {
	if cfg.CloneLogin, err = readLogin(filepath.Join(dir, cloneFile)); err != nil {
		return err
	}
	cfg.Given, err = readGiven(dir)
	return err
}

// givenName is the form of the name of a secret, which is the name of its file.
var givenName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,63}$`)

// readGiven reads the values of the given slots, one file each, beside the login
// of the clone. A mounted Secret also has ..data and a folder for each moment,
// which its names are links into; those are passed by. Any other name ends the
// start. An error names the file, never what is in it.
func readGiven(dir string) (map[string][]byte, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	given := map[string][]byte{}
	for _, e := range entries {
		n := e.Name()
		if strings.HasPrefix(n, "..") || n == cloneFile {
			continue
		}
		path := filepath.Join(dir, n)
		if !givenName.MatchString(n) {
			return nil, fmt.Errorf("%q is not the name of a secret", path)
		}
		if len(given) == wire.MaxCredentials {
			return nil, fmt.Errorf("%s has more than %d secrets", dir, wire.MaxCredentials)
		}
		// Asked before the open: a pipe would hold the start for ever.
		info, err := os.Stat(path)
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			return nil, errors.New(path + " is not a file")
		}
		// The limit is that of the login.
		if given[n], err = readLogin(path); err != nil {
			return nil, err
		}
	}
	return given, nil
}

// channels are the three connections of the injector, however it got them.
type channels struct {
	control, records io.ReadWriteCloser
	streams          *net.UnixConn
	line             *net.UnixConn // nil: the run has no line to a Mac
}

// named takes the connections opened over named sockets.
func named(set *pairsock.Set) channels {
	return channels{
		control: set.Take(pairsock.Keeper, pairsock.Control),
		records: set.Take(pairsock.Keeper, pairsock.Records),
		streams: set.Take(pairsock.Proxy, pairsock.Streams),
		line:    set.Take(pairsock.Line, pairsock.Streams),
	}
}

// inherited takes the descriptors aviaryd passed.
func inherited(d descriptors) (channels, error) {
	control, err := channel(d.control, "control")
	if err != nil {
		return channels{}, fmt.Errorf("--control-fd: %w", err)
	}
	records, err := channel(d.record, "records")
	if err != nil {
		_ = control.Close()
		return channels{}, fmt.Errorf("--record-fd: %w", err)
	}
	streams, err := unixConn(d.proxy, "proxy")
	if err != nil {
		_, _ = control.Close(), records.Close()
		return channels{}, fmt.Errorf("--proxy-fd: %w", err)
	}
	return channels{control: control, records: records, streams: streams}, nil
}

// serve runs the injector until its channels end. newServer is inject.New; a
// test takes its place to see the configuration that is really used.
func serve(o options, log *slog.Logger, sig <-chan os.Signal, newServer func(inject.Config) (*inject.Server, error)) (int, error) {
	cfg := inject.Config{RunID: o.runID, Logger: log}
	if err := upstream(&cfg); err != nil {
		return 1, err
	}
	var ch channels
	var err error
	if o.pod.On() {
		cfg.Sealing = true
		// Before any key is read, from a file or from the keeper.
		if err := nodump.Set(); err != nil {
			return 1, err
		}
		if cfg.SignIns, err = readSignIns(o.agents); err != nil {
			return 1, err
		}
		if o.given != "" {
			// Before the filter, which lets no file be opened.
			if err := readPod(o.given, &cfg); err != nil {
				return 1, err
			}
		}
		// The certificate roots are loaded, before the filter as on a Mac
		// before the first byte from av-proxy.
		set, err := o.pod.StartSignal(sig)
		if errors.Is(err, podmode.ErrStopped) {
			return 0, nil
		}
		if err != nil {
			return 1, err
		}
		ch = named(set)
	} else if ch, err = inherited(o.fds); err != nil {
		return 1, err
	}
	control, records, streams := ch.control, ch.records, ch.streams
	defer func() { _ = control.Close() }()
	defer func() { _ = records.Close() }()

	if ch.line != nil {
		defer func() { _ = ch.line.Close() }()
		cfg.Line = passfd.New(ch.line).Open
	}
	cfg.Records = records
	srv, err := newServer(cfg)
	if err != nil {
		_ = streams.Close()
		return 1, err
	}
	// SIGTERM ends the run like a stop: closing the control channel ends
	// Run, which then closes every stream.
	var signalled atomic.Bool
	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-sig:
			signalled.Store(true)
			_ = control.Close()
		case <-done:
		}
	}()
	err = srv.Run(control, &proxySource{conn: streams})
	if err != nil && signalled.Load() && errors.Is(err, inject.ErrControlLost) {
		return 0, nil
	}
	if err != nil {
		return 1, err
	}
	return 0, nil
}

// proxySource takes the streams av-proxy sends over its channel.
type proxySource struct {
	conn *net.UnixConn
}

func (p *proxySource) Accept() (net.Conn, error) {
	f, err := proxy.ReceiveInjectorStream(p.conn)
	if err != nil {
		return nil, err
	}
	c, err := net.FileConn(f)
	_ = f.Close()
	return c, err
}

func (p *proxySource) Close() error { return p.conn.Close() }

// channel takes an inherited descriptor that must be a pipe or a stream
// socket.
func channel(fd int, label string) (*os.File, error) {
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return nil, fmt.Errorf("descriptor %d is not open: %w", fd, err)
	}
	switch st.Mode & syscall.S_IFMT {
	case syscall.S_IFIFO:
	case syscall.S_IFSOCK:
		if kind, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE); err != nil || kind != syscall.SOCK_STREAM {
			return nil, errors.New("not a stream socket")
		}
	default:
		// A regular file or a terminal is refused, as in
		// av-proxy and av-netstack.
		return nil, errors.New("not a pipe or a stream socket")
	}
	if err := syscall.SetNonblock(fd, true); err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), label), nil
}

// unixConn takes an inherited descriptor that must be a Unix stream socket.
func unixConn(fd int, label string) (*net.UnixConn, error) {
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return nil, fmt.Errorf("descriptor %d is not open: %w", fd, err)
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFSOCK {
		return nil, errors.New("not a socket")
	}
	if kind, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE); err != nil || kind != syscall.SOCK_STREAM {
		return nil, errors.New("not a stream socket")
	}
	f := os.NewFile(uintptr(fd), label)
	c, err := net.FileConn(f)
	_ = f.Close()
	if err != nil {
		return nil, err
	}
	uc, ok := c.(*net.UnixConn)
	if !ok {
		_ = c.Close()
		return nil, errors.New("not a Unix socket")
	}
	return uc, nil
}
