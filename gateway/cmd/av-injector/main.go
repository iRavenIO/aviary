// Command av-injector is the credential injector and the only outbound
// dialer of one run (spec 10.2, 10.7; plan rulings G3, G5, G6, G11, G18).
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
// Secrets arrive only in the injector-config control frame, never on the
// command line, in the environment or in a file. They stay in memory and are
// never logged.
//
// It writes JSON lines to standard error. It exits with status 0 after a
// stop message or SIGTERM, with 1 when a channel fails or a control frame is
// refused, and with 2 on bad flags.
package main

import (
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"sync/atomic"
	"syscall"

	"gitlab.com/koushamad/aviary/gateway/internal/inject"
	"gitlab.com/koushamad/aviary/gateway/internal/proxy"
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
	// Spec is silent: no frame carries the run id, and the injector header
	// names one, so aviaryd passes it as a flag, as for av-proxy.
	fs.StringVar(&o.runID, "run-id", "", "the run this injector serves")
	fs.BoolVar(&o.version, "version", false, "print the name and version")
	if err := fs.Parse(args); err != nil {
		return o, err
	}
	if fs.NArg() != 0 {
		return o, errors.New("unexpected arguments")
	}
	if o.version {
		return o, nil
	}
	if err := o.fds.check(); err != nil {
		return o, err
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
	code, err := serve(o, log, sig)
	if err != nil {
		log.Error("failed", "reason", err.Error())
	}
	return code
}

func serve(o options, log *slog.Logger, sig <-chan os.Signal) (int, error) {
	roots, err := x509.SystemCertPool()
	if err != nil {
		return 1, fmt.Errorf("system certificate roots: %w", err)
	}
	control, err := channel(o.fds.control, "control")
	if err != nil {
		return 1, fmt.Errorf("--control-fd: %w", err)
	}
	defer func() { _ = control.Close() }()
	records, err := channel(o.fds.record, "records")
	if err != nil {
		return 1, fmt.Errorf("--record-fd: %w", err)
	}
	defer func() { _ = records.Close() }()
	streams, err := unixConn(o.fds.proxy, "proxy")
	if err != nil {
		return 1, fmt.Errorf("--proxy-fd: %w", err)
	}

	srv, err := inject.New(inject.Config{
		RunID: o.runID, Records: records, Logger: log,
		Dial: inject.GuardDial, Roots: roots,
	})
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
		// Spec is silent: a regular file or a terminal is refused, as in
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
