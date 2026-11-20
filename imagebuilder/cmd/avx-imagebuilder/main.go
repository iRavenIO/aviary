// Command avx-imagebuilder downloads and prepares OS images for aviaryd.
//
// Subcommands:
//
//	fetch -dir <folder>   download the pinned Ubuntu image and check it
//	convert               qcow2 to RAW (not built yet)
//	seed                  cloud-init seed ISO (not built yet)
//	version               print the name and version
//
// Events go to stderr as JSON lines, which aviaryd collects (spec 15.7).
// A result goes to stdout as one JSON object. Exit codes: 0 success,
// 1 failure, 2 wrong usage.
package main

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/imagebuilder/internal/fetch"
	"gitlab.com/koushamad/aviary/imagebuilder/internal/netcheck"
)

const (
	name    = "avx-imagebuilder"
	version = "0.0.0"
)

const (
	exitOK      = 0
	exitFailure = 1
	exitUsage   = 2
)

func banner() string {
	return name + " " + version
}

// deps are what the commands reach the outside world with. Tests replace them.
type deps struct {
	source fetch.Source
	// verifier checks the signature of SHA256SUMS. It is nil until package
	// verify exists (M1 plan, task 25); fetch refuses to run without it.
	verifier fetch.SignatureVerifier
	dial     fetch.DialFunc
	// roots are the trusted certificate authorities. Nil means the system roots.
	roots *x509.CertPool
}

func productDeps() deps {
	guard := &netcheck.Guard{}
	return deps{
		source:   fetch.Pinned,
		verifier: nil,
		dial:     guard.DialContext,
	}
}

func newLogger(w io.Writer) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, nil)).With("helper", name)
}

func usage(w io.Writer) {
	_, _ = fmt.Fprintf(w, "usage: %s fetch -dir <folder> | convert | seed | version\n", name)
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer, d deps) int {
	log := newLogger(stderr)
	if len(args) == 0 {
		usage(stderr)
		return exitUsage
	}
	switch args[0] {
	case "version":
		if _, err := fmt.Fprintln(stdout, banner()); err != nil {
			return exitFailure
		}
		return exitOK
	case "fetch":
		return runFetch(ctx, args[1:], stdout, stderr, log, d)
	case "convert", "seed":
		log.Error("command.unavailable", "command", args[0], "error", "this command is not built yet")
		return exitFailure
	default:
		log.Error("command.unknown", "command", args[0])
		usage(stderr)
		return exitUsage
	}
}

func runFetch(ctx context.Context, args []string, stdout, stderr io.Writer, log *slog.Logger, d deps) int {
	fs := flag.NewFlagSet("fetch", flag.ContinueOnError)
	fs.SetOutput(stderr)
	dir := fs.String("dir", "", "absolute path of the download folder, downloads/<os-image>/ in the data folder")
	if err := fs.Parse(args); err != nil {
		return exitUsage
	}
	if *dir == "" || fs.NArg() != 0 {
		usage(stderr)
		return exitUsage
	}
	c := &fetch.Client{
		HTTP:       fetch.NewHTTPClient(d.dial, d.roots),
		Log:        log,
		RetryDelay: 2 * time.Second,
	}
	m, err := fetch.FetchImage(ctx, c, d.source, *dir, d.verifier)
	if err != nil {
		log.Error("fetch.failed", "error", err.Error(), "verified", false)
		return exitFailure
	}
	enc := json.NewEncoder(stdout)
	if err := enc.Encode(m); err != nil {
		log.Error("fetch.failed", "error", err.Error())
		return exitFailure
	}
	return exitOK
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx, os.Args[1:], os.Stdout, os.Stderr, productDeps())
	stop()
	os.Exit(code)
}
