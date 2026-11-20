// Command av-netstack is the network stack of one VM (spec 10.2, plan task 27).
//
// aviaryd starts it for a build VM through the helper supervisor and hands it
// the host end of the VM's datagram socket pair at a fixed descriptor
// (spec 14.4). It serves DHCP with the static lease of spec 10.2 to the VM's
// MAC address. Built with the Go build tag aviary_devrelay, as Debug builds
// of Aviary are, it also relays DNS and TCP to ports 80 and 443 (plan ruling
// Q1). Built without it, as every Release build is, it has no relay and
// answers DHCP and nothing else.
//
// Usage: av-netstack --fd 3 --mac 02:xx:xx:xx:xx:xx
//
// It writes JSON lines to standard error (spec 15.7) and exits on SIGTERM
// with status 0, or with status 1 when the VM's link fails or the aviaryd that
// started it has gone.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/sirupsen/logrus"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
)

const (
	name    = "av-netstack"
	version = "0.0.0"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	ctx, cancel := context.WithCancelCause(ctx)
	go watchParent(ctx, os.Getppid, parentPoll, func() { cancel(errParentGone) })
	code := run(ctx, os.Args[1:], os.Stdout, os.Stderr)
	cancel(nil)
	stop()
	os.Exit(code)
}

// errParentGone ends the netstack when aviaryd has gone.
var errParentGone = errors.New("aviaryd, which started av-netstack, has gone")

// parentPoll is how often the parent is checked. Spec is silent: one second.
const parentPoll = time.Second

// watchParent calls gone once when the parent process changes, until ctx is
// done. A read on a datagram socket does not end when its peer closes, so a
// netstack whose aviaryd died would otherwise run for ever: aviaryd stops it
// with SIGTERM before it closes the VM's end, but a dead aviaryd cannot.
func watchParent(ctx context.Context, getppid func() int, every time.Duration, gone func()) {
	first := getppid()
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		if getppid() != first || first == 1 {
			gone()
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// run is the whole command. It returns the exit status.
func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	logger := slog.New(slog.NewJSONHandler(stderr, nil)).With("helper", name)
	// The library's own lines go to standard error as JSON too.
	logrus.SetOutput(stderr)
	logrus.SetFormatter(&logrus.JSONFormatter{})

	flags := flag.NewFlagSet(name, flag.ContinueOnError)
	flags.SetOutput(stderr)
	fd := flags.Int("fd", 3, "inherited datagram socket to the VM")
	mac := flags.String("mac", "", "the VM's MAC address, for the static lease")
	showVersion := flags.Bool("version", false, "print the version and exit")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if *showVersion {
		_, _ = fmt.Fprintln(stdout, name+" "+version)
		return 0
	}
	if flags.NArg() != 0 {
		logger.Error("unexpected arguments", "arguments", flags.Args())
		return 2
	}
	if *fd < 3 {
		logger.Error("the VM's socket must be a descriptor of 3 or above", "fd", *fd)
		return 2
	}

	conn, err := vmConn(*fd)
	if err != nil {
		logger.Error("cannot use the VM's socket", "fd", *fd, "reason", err.Error())
		return 1
	}
	n, err := netstack.New(netstack.Config{GuestMAC: *mac, Logger: logger})
	if err != nil {
		_ = conn.Close()
		logger.Error("cannot build the netstack", "reason", err.Error())
		return 1
	}
	if err := installRelay(n, logger); err != nil {
		_ = conn.Close()
		logger.Error("cannot install the relay", "reason", err.Error())
		return 1
	}
	logger.Info("ready", "version", version, "pid", os.Getpid(), "relay", relayBuilt)
	err = n.Serve(ctx, conn)
	d := n.Drops()
	logger.Info("drops",
		"shortFrames", d.ShortFrames.Load(), "longFrames", d.LongFrames.Load(),
		"foreignFrames", d.ForeignFrames.Load(), "tcp", d.TCP.Load(), "udp", d.UDP.Load())
	if ctx.Err() != nil {
		if cause := context.Cause(ctx); errors.Is(cause, errParentGone) {
			logger.Error("stopped", "reason", cause.Error())
			return 1
		}
		logger.Info("stopped")
		return 0
	}
	reason := "the VM's link ended"
	if err != nil {
		reason = err.Error()
	}
	logger.Error("link ended", "reason", reason)
	return 1
}

// vmConn takes the inherited descriptor fd, which must be a datagram socket.
func vmConn(fd int) (net.Conn, error) {
	kind, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil {
		return nil, fmt.Errorf("descriptor %d is not a socket: %w", fd, err)
	}
	if kind != syscall.SOCK_DGRAM {
		return nil, errors.New("the VM's socket is not a datagram socket")
	}
	file := os.NewFile(uintptr(fd), "vm-network")
	conn, err := net.FileConn(file)
	_ = file.Close()
	if err != nil {
		return nil, err
	}
	return conn, nil
}
