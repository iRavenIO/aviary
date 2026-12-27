// aviary-core keeps the log and the files of all runs of a cluster.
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
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/cluster"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runapi"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
)

type settings struct {
	namespace, folder string
	records, health   string
	calls             string
	data, keys        string
	newSealKeys       string
	quota, reserve    int64
	resultDays        int
	connections       int
}

const usage = `aviary-core keeps the log and the files of all runs of a cluster.

  aviary-core [flags]             run the core
  aviary-core make-keys <folder>  make the three keys of a new core
  aviary-core identity <folder>   write the public halves of the seal keys in a folder to the standard output,
                                  as the identity_file of a client

`

func parse(args []string, out io.Writer) (settings, error) {
	var s settings
	flags := flag.NewFlagSet("aviary-core", flag.ContinueOnError)
	flags.SetOutput(out)
	flags.Usage = func() { _, _ = io.WriteString(out, usage); flags.PrintDefaults() }
	flags.StringVar(&s.namespace, "system-namespace", "aviary-system", "the namespace of the operator, the relay and the core")
	flags.StringVar(&s.folder, "place-folder", "", "read the runs and accesses from this folder and not from a cluster")
	flags.StringVar(&s.records, "listen-records", ":8445", "the address for keepers")
	flags.StringVar(&s.calls, "listen-calls", ":8443", "the address for clients of the run API")
	flags.StringVar(&s.health, "listen-health", ":8081", "the address of /healthz and /readyz")
	flags.StringVar(&s.data, "data", "/var/lib/aviary", "the core's volume")
	flags.StringVar(&s.keys, "keys", "/etc/aviary/keys", "the folder with the keys; not on the volume")
	flags.StringVar(&s.newSealKeys, "new-seal-keys", "", "the fingerprint of new seal keys, which this volume does not know yet")
	flags.Int64Var(&s.quota, "quota", 10<<30, "the bytes that one run may keep")
	flags.IntVar(&s.resultDays, "result-days", 30, "for how many days the results of a run stay after its end")
	flags.Int64Var(&s.reserve, "reserve", 64<<20, "the bytes that are held back for the end of the runs when the disk is full")
	flags.IntVar(&s.connections, "connections", 2000, "how many connections at once, for each address")
	if err := flags.Parse(args); err != nil {
		return s, err
	}
	switch {
	case flags.NArg() > 0:
		return s, fmt.Errorf("unknown argument %q", flags.Arg(0))
	case s.resultDays < 1 || s.resultDays > 3650:
		return s, errors.New("--result-days is a number from 1 to 3650")
	case s.quota < 1 || s.reserve < 1 || s.connections < 1:
		return s, errors.New("--quota, --reserve and --connections need a number above zero")
	case s.newSealKeys != "" && !runkey.IsDigest(s.newSealKeys):
		return s, errors.New("--new-seal-keys is a fingerprint: sha384: and 96 digits")
	case within(s.keys, s.data):
		return s, errors.New("--keys is on the volume of --data: whoever copies the volume would have the keys too")
	case s.folder != "" && within(s.folder, s.data):
		return s, errors.New("--place-folder is on the volume of --data: the mark would be put back with it")
	}
	return s, nil
}

// within is true when a path is the folder or below it, also through links.
func within(path, folder string) bool {
	real := func(path string) string {
		if absolute, err := filepath.Abs(path); err == nil {
			path = absolute
		}
		// What is not there yet has the links of the folder above it.
		for above, rest := path, ""; ; above, rest = filepath.Dir(above), filepath.Join(filepath.Base(above), rest) {
			if followed, err := filepath.EvalSymlinks(above); err == nil {
				return filepath.Join(followed, rest)
			}
			if above == filepath.Dir(above) {
				return path
			}
		}
	}
	relative, err := filepath.Rel(real(folder), real(path))
	return err == nil && relative != ".." && !strings.HasPrefix(relative, "../")
}

// version is set by the build from the tag (images/services.Dockerfile).
var version = "0.0.0"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("aviary-core", version)
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	err := run(ctx, os.Args[1:], os.Stderr)
	switch {
	case errors.Is(err, flag.ErrHelp):
	case err != nil:
		fmt.Fprintln(os.Stderr, "aviary-core:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, out io.Writer) error {
	if len(args) > 0 && args[0] == "make-keys" {
		if len(args) != 2 {
			return errors.New("make-keys needs one folder")
		}
		keys, err := core.MakeFileKeys(args[1])
		if err != nil {
			return err
		}
		fingerprint, err := core.FingerprintOf(keys)
		if err == nil {
			_, err = fmt.Fprintln(out, "the fingerprint of the seal keys, for clients:", fingerprint)
		}
		return err
	}
	if len(args) > 0 && args[0] == "identity" {
		if len(args) != 2 {
			return errors.New("identity needs one folder")
		}
		return writeIdentity(core.FileKeys(args[1]), os.Stdout, out)
	}
	s, err := parse(args, out)
	if err != nil {
		return err
	}
	return serve(ctx, s, slog.New(slog.NewJSONHandler(out, nil)), nil)
}

// writeIdentity writes nothing but the public halves to file, and their fingerprint for a person to say.
func writeIdentity(keys core.FileKeys, file, say io.Writer) error {
	public, err := core.PublicOf(keys)
	if err != nil {
		return err
	}
	text, err := public.Bytes()
	if err != nil {
		return err
	}
	if _, err := file.Write(append(text, '\n')); err != nil {
		return err
	}
	_, err = fmt.Fprintln(say, "the fingerprint of these keys:", public.Fingerprint())
	return err
}

const (
	// watchEvery is how often the place is read, and showEvery how often the keys are shown again.
	watchEvery = 5 * time.Second
	showEvery  = time.Minute
	// expireEvery is how often the days of the results are counted down.
	expireEvery = 10 * time.Minute
)

// ending is how long a request may still take when the program was told to end.
var ending = 20 * time.Second

// health answers the kubelet. It does not look at the API server: a core that cannot read who may enter still takes
// what the keepers have.
type health struct{ core atomic.Pointer[core.Core] }

func (h *health) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	c := h.core.Load()
	stopped := false
	if c != nil {
		select {
		case <-c.Stopped():
			stopped = true
		default:
		}
	}
	switch {
	case r.URL.Path == "/healthz" && !stopped, r.URL.Path == "/readyz" && c != nil && !stopped:
		_, _ = io.WriteString(w, "ok\n")
	case r.URL.Path == "/healthz", r.URL.Path == "/readyz":
		http.Error(w, "not now", http.StatusServiceUnavailable)
	default:
		http.NotFound(w, r)
	}
}

func placeOf(s settings) (cluster.Source, error) {
	if s.folder != "" {
		return cluster.Folder(s.folder), nil
	}
	return cluster.InCluster(s.namespace)
}

// serve runs a core until the context ends or something fails. ready, for a test, hears the addresses.
func serve(ctx context.Context, s settings, log *slog.Logger, ready func(records, calls, health string)) (err error) {
	source, err := placeOf(s)
	if err != nil {
		return err
	}
	failed := make(chan error, 3)
	var servers []*http.Server
	start := func(server *http.Server, l net.Listener, secure bool) {
		servers = append(servers, server)
		go func() {
			var err error
			if secure {
				err = server.ServeTLS(session.Limit(l, s.connections), "", "")
			} else {
				err = server.Serve(l)
			}
			if !errors.Is(err, http.ErrServerClosed) {
				failed <- err
			}
		}()
	}
	defer func() {
		for _, server := range servers {
			_ = server.Close()
		}
	}()

	state := &health{}
	healthAt, err := net.Listen("tcp", s.health)
	if err != nil {
		return err
	}
	start(&http.Server{Handler: state, ReadTimeout: 5 * time.Second, WriteTimeout: 5 * time.Second, MaxHeaderBytes: 8 << 10}, healthAt, false)

	directory := cluster.NewDirectory(source, nil, log)
	keys := core.FileKeys(s.keys)
	c, err := core.Open(ctx, core.Options{Dir: s.data, Keys: keys, StoreKey: keys, Marks: source, Quota: s.quota, ResultDays: s.resultDays, Reserve: s.reserve,
		NewSealKeys: s.newSealKeys,
		Origin:      directory.Origin, Log: log})
	if err != nil {
		return err
	}
	defer func() {
		// Nobody writes any more when the core closes, also after an end that was not orderly.
		for _, server := range servers {
			_ = server.Close()
		}
		err = errors.Join(err, c.Close())
	}()
	if err := source.Publish(ctx, c.Identity().Keys); err != nil {
		return fmt.Errorf("the ids of the seal keys were not shown to the operator: %w", err)
	}
	prover, err := session.NewProver(c.Identity(), c.SignSession, nil)
	if err != nil {
		return err
	}
	recordsAt, err := net.Listen("tcp", s.records)
	if err != nil {
		return err
	}
	callsAt, err := net.Listen("tcp", s.calls)
	if err != nil {
		_ = recordsAt.Close()
		return err
	}
	quiet := slog.NewLogLogger(log.Handler(), slog.LevelDebug)
	start(intake.NewServer(c, prover, directory.Keeper, quiet), recordsAt, true)
	start(runapi.NewServer(&runapi.API{Core: c, Directory: directory, Log: log, Dial: func(ctx context.Context, address, key string) (net.Conn, error) {
		under, err := new(net.Dialer).DialContext(ctx, "tcp", address)
		if err != nil {
			return nil, err
		}
		return prover.Open(ctx, under, key)
	}}, prover, quiet), callsAt, true)
	state.core.Store(c)
	log.Info("the core works", "sender", c.Identity().Sender, "fingerprint", c.Identity().Fingerprint(), "records", recordsAt.Addr().String(),
		"calls", callsAt.Addr().String())
	if ready != nil {
		ready(recordsAt.Addr().String(), callsAt.Addr().String(), healthAt.Addr().String())
	}

	watcher, shown := newWatcher(c, log), time.Now()
	// time.Since counts on when the clock is set, so a clock that jumps ages nothing.
	counted := time.Now()
	expire := func() {
		passed := time.Since(counted)
		counted = time.Now()
		if err := c.Expire(ctx, passed); err != nil && ctx.Err() == nil {
			log.Error("results whose time is over were not all removed", "error", err)
		}
	}
	expire()
	tick := time.NewTicker(watchEvery)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			log.Info("the core ends")
			state.core.Store(nil)
			end, cancel := context.WithTimeout(context.Background(), ending)
			defer cancel()
			for _, server := range servers[1:] {
				if err := server.Shutdown(end); err != nil {
					log.Warn("a request was cut off at the end", "error", err)
				}
			}
			return nil
		case <-c.Stopped():
			// Close says why.
			return errors.New("the core has stopped")
		case err := <-failed:
			return err
		case <-tick.C:
		}
		look, cancel := context.WithTimeout(ctx, 30*time.Second)
		// Refresh tells its troubles itself. An old picture says nothing about a run that is gone.
		if directory.Refresh(look) == nil {
			if listing, err := directory.Runs(look); err == nil {
				watcher.look(look, listing)
			}
		}
		if time.Since(counted) >= expireEvery {
			expire()
		}
		if time.Since(shown) >= showEvery {
			if err := source.Publish(look, c.Identity().Keys); err != nil && ctx.Err() == nil {
				log.Error("the ids of the seal keys were not shown to the operator", "error", err)
			}
			shown = time.Now()
		}
		cancel()
	}
}
