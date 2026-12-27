// Command av-remote is the daemon's helper for the runs on a cluster. The daemon speaks to it over one inherited socket.
package main

import (
	"context"
	"errors"
	"flag"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/iRavenIO/aviary/go/client/internal/remote"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	code := run(ctx, os.Args[1:], os.Stderr)
	stop()
	os.Exit(code)
}

// run says nothing about a run, a place or a message: only that it works, and why it ends.
func run(ctx context.Context, args []string, stderr io.Writer) int {
	log := slog.New(slog.NewJSONHandler(stderr, nil)).With("component", "av-remote")
	flags := flag.NewFlagSet("av-remote", flag.ContinueOnError)
	flags.SetOutput(io.Discard) // it would repeat a wrong argument
	fd := flags.Int("socket-fd", -1, "the inherited socket to the daemon")
	folder := flags.String("folder", "", "the only folder for files")
	if flags.Parse(args) != nil || flags.NArg() > 0 || *fd < 3 || !filepath.IsAbs(*folder) {
		log.Error("usage: av-remote --socket-fd <3 or more> --folder <absolute path>")
		return 2
	}
	line, err := socket(*fd)
	if err != nil {
		log.Error("the socket cannot be used")
		return 2
	}
	defer func() { _ = line.Close() }()
	defer context.AfterFunc(ctx, func() { _ = line.Close() })()
	log.Info("ready")
	err = remote.Serve(ctx, line, *folder)
	switch {
	case ctx.Err() != nil:
		log.Info("stopped", "reason", "told to")
	case err != nil:
		log.Error("stopped", "reason", err.Error())
		return 1
	default:
		log.Info("stopped", "reason", "the daemon closed the socket")
	}
	return 0
}

func socket(fd int) (net.Conn, error) {
	f := os.NewFile(uintptr(fd), "daemon")
	if f == nil {
		return nil, errors.New("no such descriptor")
	}
	defer func() { _ = f.Close() }()
	return net.FileConn(f)
}
