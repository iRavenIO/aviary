// Command avx-imagebuilder downloads and prepares OS images for aviaryd.
//
// Subcommands:
//
//	fetch -dir <folder>
//	    download the pinned Ubuntu image, check its signature and checksum
//	convert -in <qcow2> -out <raw> -size <bytes>
//	    qcow2 to a sparse RAW grown to the size
//	seed -templates <dir> -guest <binary> -unit <unit file> -image-id <base id>
//	    -instance-id <build id> -agent <id> -agent-version <version> -out <iso>
//	    the cloud-init NoCloud seed ISO
//	version
//	    print the name and version
//
// Every path is absolute. Events go to stderr as JSON lines, which aviaryd
// collects (spec 15.7). A result goes to stdout as one JSON object: fetch
// prints a fetch.Marker, convert and seed print {"path": <output>, ...}.
// convert and seed leave their output only on success. Exit codes:
// 0 success, 1 failure, 2 wrong usage.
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
	"path/filepath"
	"syscall"
	"time"

	qcowlog "github.com/lima-vm/go-qcow2reader/log"

	"gitlab.com/koushamad/aviary/imagebuilder/internal/fetch"
	"gitlab.com/koushamad/aviary/imagebuilder/internal/netcheck"
	"gitlab.com/koushamad/aviary/imagebuilder/internal/qcow"
	"gitlab.com/koushamad/aviary/imagebuilder/internal/seed"
	"gitlab.com/koushamad/aviary/imagebuilder/internal/verify"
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
	// verifier checks the signature of SHA256SUMS against the bundled key.
	// fetch refuses to run without one.
	verifier fetch.SignatureVerifier
	dial     fetch.DialFunc
	// roots are the trusted certificate authorities. Nil means the system roots.
	roots *x509.CertPool
	// pins are the Node.js and Claude Code downloads the seed installs.
	pins seed.Pins
}

// productDeps are the product's dependencies. An error means the bundled
// key is not usable, which is a fault of the build.
func productDeps() (deps, error) {
	guard := &netcheck.Guard{}
	v, err := verify.Bundled()
	if err != nil {
		return deps{}, err
	}
	return deps{
		source:   fetch.Pinned,
		verifier: v,
		dial:     guard.DialContext,
		pins:     seed.Pinned(),
	}, nil
}

func newLogger(w io.Writer) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, nil)).With("helper", name)
}

func usage(w io.Writer) {
	_, _ = fmt.Fprintf(w, "usage: %s fetch -dir <folder>\n"+
		"       %s convert -in <qcow2> -out <raw> -size <bytes>\n"+
		"       %s seed -templates <dir> -guest <binary> -unit <unit file> -image-id <base id>\n"+
		"           -instance-id <build id> -agent <id> -agent-version <version> -out <iso>\n"+
		"       %s version\n", name, name, name, name)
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
	case "convert":
		return runConvert(ctx, args[1:], stdout, stderr, log)
	case "seed":
		return runSeed(args[1:], stdout, stderr, log, d)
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

// parseFlags parses a command's flags. It returns false when the command line
// is wrong: a flag that does not parse, an extra argument, or a required flag
// that is empty or, for a path, not absolute.
func parseFlags(fs *flag.FlagSet, args []string, required, paths []string) bool {
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 {
		return false
	}
	for _, n := range required {
		if fs.Lookup(n).Value.String() == "" {
			return false
		}
	}
	for _, n := range paths {
		if !filepath.IsAbs(fs.Lookup(n).Value.String()) {
			return false
		}
	}
	return true
}

// writeResult prints the command's result on stdout.
func writeResult(stdout io.Writer, log *slog.Logger, event string, v any) int {
	if err := json.NewEncoder(stdout).Encode(v); err != nil {
		log.Error(event, "error", err.Error())
		return exitFailure
	}
	return exitOK
}

func runConvert(ctx context.Context, args []string, stdout, stderr io.Writer, log *slog.Logger) int {
	fs := flag.NewFlagSet("convert", flag.ContinueOnError)
	fs.SetOutput(stderr)
	in := fs.String("in", "", "absolute path of the verified qcow2 image")
	out := fs.String("out", "", "absolute path of the RAW file to write; it must not exist")
	size := fs.Int64("size", 0, "size in bytes the RAW file is grown to")
	if !parseFlags(fs, args, []string{"in", "out"}, []string{"in", "out"}) || *size <= 0 {
		usage(stderr)
		return exitUsage
	}
	// The qcow2 reader logs its warnings through the standard logger; they go
	// to stderr as events instead.
	qcowlog.SetWarnFunc(func(s string) { log.Warn("convert.warning", "text", s) })
	log.Info("convert.start", "in", *in, "out", *out, "bytes", *size)
	res, err := qcow.Convert(ctx, *in, *out, *size)
	if err != nil {
		log.Error("convert.failed", "error", err.Error())
		return exitFailure
	}
	log.Info("convert.done", "path", res.Path, "bytes", res.Bytes, "virtualBytes", res.VirtualBytes)
	return writeResult(stdout, log, "convert.failed", res)
}

// maxUnitBytes is the largest unit file read. Spec is silent: 64 KiB is far
// above a systemd unit.
const maxUnitBytes = 64 << 10

// seedResult is what seed prints on stdout.
type seedResult struct {
	Path  string   `json:"path"`
	Label string   `json:"label"`
	Files []string `json:"files"`
}

func runSeed(args []string, stdout, stderr io.Writer, log *slog.Logger, d deps) int {
	fs := flag.NewFlagSet("seed", flag.ContinueOnError)
	fs.SetOutput(stderr)
	templates := fs.String("templates", "", "absolute path of the cloud-init templates folder")
	guest := fs.String("guest", "", "absolute path of the Linux guest binary")
	unit := fs.String("unit", "", "absolute path of aviary-guest.service")
	imageID := fs.String("image-id", "", "id of the base image being built")
	instanceID := fs.String("instance-id", "", "cloud-init instance id: the build id")
	agent := fs.String("agent", "", "id of the agent the base installs: claude-code or codex")
	agentVersion := fs.String("agent-version", "", "the agent definition's pinned version")
	out := fs.String("out", "", "absolute path of the ISO to write; it must not exist")
	paths := []string{"templates", "guest", "unit", "out"}
	required := append([]string{"image-id", "instance-id", "agent", "agent-version"}, paths...)
	if !parseFlags(fs, args, required, paths) {
		usage(stderr)
		return exitUsage
	}
	fail := func(err error) int {
		log.Error("seed.failed", "error", err.Error())
		return exitFailure
	}
	if err := d.pins.Check(*agent, *agentVersion); err != nil {
		return fail(err)
	}
	unitText, err := readSmall(*unit, maxUnitBytes)
	if err != nil {
		return fail(fmt.Errorf("unit file: %w", err))
	}
	log.Info("seed.start", "out", *out, "imageId", *imageID, "instanceId", *instanceID,
		"agent", *agent, "agentVersion", *agentVersion, "node", d.pins.Node.Version)
	s, err := seed.Render(os.DirFS(*templates), seed.Values{
		ImageID:           *imageID,
		InstanceID:        *instanceID,
		GuestUnit:         string(unitText),
		Agent:             *agent,
		Node:              d.pins.Node,
		Chromium:          d.pins.Chromium,
		ChromeDevtoolsMCP: d.pins.ChromeDevtoolsMCP,
		ClaudeCode:        d.pins.ClaudeCode,
		Codex:             d.pins.Codex,
	})
	if err != nil {
		return fail(err)
	}
	c, err := seed.WriteISO(*out, s, *guest)
	if err != nil {
		return fail(err)
	}
	res := seedResult{Path: *out, Label: c.Label}
	for _, f := range c.Files {
		res.Files = append(res.Files, f.LinuxName)
	}
	log.Info("seed.done", "path", res.Path, "label", res.Label, "files", res.Files)
	return writeResult(stdout, log, "seed.failed", res)
}

// readSmall reads a regular file of at most limit bytes.
func readSmall(path string, limit int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	st, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() {
		return nil, fmt.Errorf("%s is not a regular file", path)
	}
	b, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(b)) > limit {
		return nil, fmt.Errorf("%s is larger than %d bytes", path, limit)
	}
	return b, nil
}

func main() {
	d, err := productDeps()
	if err != nil {
		newLogger(os.Stderr).Error("key.invalid", "error", err.Error())
		os.Exit(exitFailure)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx, os.Args[1:], os.Stdout, os.Stderr, d)
	stop()
	os.Exit(code)
}
