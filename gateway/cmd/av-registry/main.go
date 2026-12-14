// Command av-registry is the pull-through registry cache of task K2. It
// serves the read side of the OCI distribution API over plain HTTP on a
// loopback address and fetches a missing manifest or blob from Docker Hub
// (registry-1.docker.io, anonymous tokens from auth.docker.io).
//
//	av-registry -root <folder> [-listen 127.0.0.1:0] [-max-blob-bytes N] [-min-free-bytes N]
//
// It prints "listening <addr>" on standard output once it accepts requests,
// writes one JSON log line per request to standard error, and exits 0 on
// SIGTERM or SIGINT, 1 on a runtime failure and 2 on bad flags.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/regcache"
)

func main() {
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, sig))
}

// loopbackAddr accepts only a literal loopback IP with a port, so the cache
// can never be offered on a network interface.
func loopbackAddr(addr string) error {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return err
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("listen address %q is not a loopback IP", host)
	}
	if port == "" {
		return errors.New("listen address has no port")
	}
	return nil
}

func run(args []string, stdout, stderr io.Writer, sig <-chan os.Signal) int {
	fs := flag.NewFlagSet("av-registry", flag.ContinueOnError)
	fs.SetOutput(stderr)
	listen := fs.String("listen", "127.0.0.1:0", "loopback address and port")
	root := fs.String("root", "", "cache folder (required)")
	maxBlob := fs.Int64("max-blob-bytes", regcache.DefaultMaxBlobBytes, "size limit of one blob")
	minFree := fs.Int64("min-free-bytes", regcache.DefaultMinFreeBytes, "free space the cache volume keeps")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *root == "" || fs.NArg() != 0 {
		_, _ = fmt.Fprintln(stderr, "av-registry: -root is required; no positional arguments")
		return 2
	}
	if *maxBlob <= 0 || *maxBlob > regcache.MaxBlobBytes {
		_, _ = fmt.Fprintln(stderr, "av-registry: -max-blob-bytes must be between 1 and", regcache.MaxBlobBytes)
		return 2
	}
	if *minFree <= 0 {
		_, _ = fmt.Fprintln(stderr, "av-registry: -min-free-bytes must be positive")
		return 2
	}
	if err := loopbackAddr(*listen); err != nil {
		_, _ = fmt.Fprintln(stderr, "av-registry:", err)
		return 2
	}
	log := slog.New(slog.NewJSONHandler(stderr, nil))
	store, err := regcache.OpenStore(*root)
	if err != nil {
		log.Error("open store", "err", err.Error())
		return 1
	}
	// The free-space check of every blob fill must work; find out now.
	free, err := regcache.FreeBytes(store.Root())
	if err != nil {
		log.Error("free space", "err", err.Error())
		return 1
	}
	log.Info("start", "free_bytes", free, "min_free_bytes", *minFree)
	counters := &regcache.Counters{}
	up := regcache.NewUpstream(regcache.UpstreamConfig{
		Base:  regcache.DefaultUpstream,
		Realm: regcache.DefaultRealm,
	}, counters)
	srv := &http.Server{
		Handler: regcache.NewServer(regcache.Config{
			Store: store, Upstream: up, Counters: counters,
			MaxBlobBytes: *maxBlob, MinFreeBytes: *minFree, Log: log,
		}),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    64 << 10,
	}
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Error("listen", "err", err.Error())
		return 1
	}
	_, _ = fmt.Fprintln(stdout, "listening", ln.Addr().String())
	errc := make(chan error, 1)
	go func() { errc <- srv.Serve(ln) }()
	select {
	case <-sig:
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
		return 0
	case err := <-errc:
		log.Error("serve", "err", err.Error())
		return 1
	}
}
