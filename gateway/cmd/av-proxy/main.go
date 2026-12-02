// Command av-proxy is the HTTP and TLS proxy of one run (spec 10.3, plan
// rulings G3 to G6, G9, G19 and G21).
//
// aviaryd starts it through the helper supervisor and passes four inherited
// descriptors, each by number:
//
//   - --netstack-fd: a Unix stream socket from av-netstack, over which each
//     TCP stream of the guest arrives with its own socket (package handoff);
//   - --injector-fd: a Unix stream socket to av-injector, over which av-proxy
//     hands one stream per allowed request;
//   - --control-fd: control messages from aviaryd (start, then allow-rule
//     and stop);
//   - --record-fd: records to aviaryd (ca-certificate first, then
//     connection, exchange, alert).
//
// --rules names the rules folder that holds the model API request schemas.
// --run-id names the run; the run CA's common name must carry it.
//
// It opens no listening socket and dials nothing. It makes the run CA itself
// at start (amendment C10) and sends only the certificate, as the first
// record. The key stays in memory, is never written and never logged.
//
// It writes JSON lines to standard error. It exits with status 0 after a
// stop message or SIGTERM, with 1 when the run CA cannot be made or sent, a
// channel fails or a control frame is refused, and with 2 on bad flags.
package main

import (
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

	"gitlab.com/koushamad/aviary/gateway/internal/modelcheck"
	"gitlab.com/koushamad/aviary/gateway/internal/proxy"
)

const (
	name    = "av-proxy"
	version = "0.0.0"
)

func main() {
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, sig))
}

// descriptors are the four inherited descriptors, by number.
type descriptors struct {
	netstack, injector, control, record int
}

func (d descriptors) check() error {
	seen := map[int]string{}
	for _, f := range []struct {
		flag string
		fd   int
	}{{"--netstack-fd", d.netstack}, {"--injector-fd", d.injector}, {"--control-fd", d.control}, {"--record-fd", d.record}} {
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
	rules   string
	runID   string
	version bool
}

func parse(args []string, stderr io.Writer) (options, error) {
	var o options
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	fs.IntVar(&o.fds.netstack, "netstack-fd", -1, "Unix stream socket from av-netstack")
	fs.IntVar(&o.fds.injector, "injector-fd", -1, "Unix stream socket to av-injector")
	fs.IntVar(&o.fds.control, "control-fd", -1, "control messages from aviaryd")
	fs.IntVar(&o.fds.record, "record-fd", -1, "records to aviaryd")
	fs.StringVar(&o.rules, "rules", "", "rules folder with the model API request schemas")
	// Spec is silent: the start frame carries no run id, and the run CA's
	// common name needs one (G6), so aviaryd passes it as a flag.
	fs.StringVar(&o.runID, "run-id", "", "the run this proxy serves")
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
	if o.rules == "" {
		return o, errors.New("--rules is required")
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
	schemas, err := modelcheck.LoadDir(o.rules)
	if err != nil {
		return 1, fmt.Errorf("rules folder: %w", err)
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
	streams, err := unixConn(o.fds.netstack, "netstack")
	if err != nil {
		return 1, fmt.Errorf("--netstack-fd: %w", err)
	}
	injector, err := unixConn(o.fds.injector, "injector")
	if err != nil {
		_ = streams.Close()
		return 1, fmt.Errorf("--injector-fd: %w", err)
	}
	defer func() { _ = injector.Close() }()

	srv, err := proxy.New(proxy.Config{
		RunID: o.runID, Schemas: schemas, Injector: proxy.NewInjectorChannel(injector),
		Records: records, Logger: log,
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
	err = srv.Run(control, proxy.NewHandoffSource(streams))
	if err != nil && signalled.Load() && errors.Is(err, proxy.ErrControlLost) {
		return 0, nil
	}
	if err != nil {
		return 1, err
	}
	return 0, nil
}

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
		// av-netstack.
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
