// aviary-operator watches the Runs of a cluster and makes, follows and removes their pods.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/netip"
	"os"
	"regexp"
	"time"

	"github.com/iRavenIO/aviary/go/operator/netcheck"
	"github.com/iRavenIO/aviary/go/operator/runs"
	"k8s.io/client-go/discovery"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	"sigs.k8s.io/controller-runtime/pkg/metrics/server"
)

// version is set by the build from the tag (images/services.Dockerfile).
var version = "0.0.0"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("aviary-operator", version)
		return
	}
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "aviary-operator:", err)
		os.Exit(1)
	}
}

var imageForm = regexp.MustCompile(`^[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$`)

func options(args []string) (runs.Config, error) {
	var cfg runs.Config
	flags := flag.NewFlagSet("aviary-operator", flag.ContinueOnError)
	flags.StringVar(&cfg.System, "system-namespace", "aviary-system", "the namespace of the operator, the relay and the core")
	flags.StringVar(&cfg.KeeperImage, "keeper-image", "", "the image of a keeper pod, with a digest")
	flags.IntVar(&cfg.MaxRuns, "max-runs", 0, "how many runs may live at once")
	flags.StringVar(&cfg.CheckNamespace, "check-namespace", "", "where the probe pods for the level vm stand; empty: no run gets that level")
	into := func(list *[]netip.Prefix) func(string) error {
		return func(s string) error {
			p, err := netip.ParsePrefix(s)
			if err == nil && p.Bits() == 0 {
				err = errors.New("this is every address")
			}
			*list = append(*list, p)
			return err
		}
	}
	flags.Func("cluster-range", "a range of the cluster itself that no run reaches: pods, services, nodes (repeat)", into(&cfg.Ranges))
	flags.Func("api-server-range", "an address of the API server, which no exception opens (repeat)", into(&cfg.APIServer))
	flags.StringVar(&cfg.Agents, "agents", "/usr/local/share/aviary/agents", "the folder of the agents' definitions")
	pullFile := flags.String("pull-login-file", "", "the login of a private registry (.dockerconfigjson), for the pods of the runs; empty: none")
	if err := flags.Parse(args); err != nil {
		return cfg, err
	}
	if *pullFile != "" {
		var err error
		if cfg.PullLogin, err = pullLogin(*pullFile); err != nil {
			return cfg, err
		}
	}
	switch {
	case flags.NArg() > 0:
		return cfg, fmt.Errorf("unknown argument %q", flags.Arg(0))
	case !imageForm.MatchString(cfg.KeeperImage):
		return cfg, errors.New("--keeper-image needs an image with a digest")
	case cfg.MaxRuns < 1:
		return cfg, errors.New("--max-runs needs a number above zero")
	case len(cfg.Ranges) == 0:
		return cfg, errors.New("--cluster-range is missing: without it a run could reach the cluster")
	case len(cfg.APIServer) == 0:
		return cfg, errors.New("--api-server-range is missing: without it an exception could open the API server")
	}
	return cfg, nil
}

// pullLogin reads the login of a registry. What is in the file never gets into an error.
func pullLogin(path string) ([]byte, error) {
	raw, err := os.ReadFile(path) //nolint:gosec // the administrator names it
	if err != nil {
		return nil, fmt.Errorf("--pull-login-file: %w", err)
	}
	var login struct {
		Auths map[string]json.RawMessage `json:"auths"`
	}
	if json.Unmarshal(raw, &login) != nil || len(login.Auths) == 0 {
		return nil, errors.New("--pull-login-file is no .dockerconfigjson with a registry in it")
	}
	return raw, nil
}

func run(args []string) error {
	cfg, err := options(args)
	if err != nil {
		return err
	}
	// The API server is not only behind the ranges that somebody typed.
	if ip, err := netip.ParseAddr(os.Getenv("KUBERNETES_SERVICE_HOST")); err == nil {
		cfg.APIServer = append(cfg.APIServer, netip.PrefixFrom(ip, ip.BitLen()))
	}
	if cfg.APITarget = net.JoinHostPort(os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")); !(netcheck.Target{Address: cfg.APITarget}).Valid() {
		return errors.New("KUBERNETES_SERVICE_HOST and KUBERNETES_SERVICE_PORT do not name the API server")
	}
	ctrl.SetLogger(zap.New())
	scheme, err := runs.Scheme()
	if err != nil {
		return err
	}
	rest, err := ctrl.GetConfig()
	if err != nil {
		return err
	}
	mgr, err := ctrl.NewManager(rest, ctrl.Options{
		Scheme:                        scheme,
		Cache:                         runs.Cache(),
		Client:                        client.Options{Cache: &client.CacheOptions{DisableFor: runs.Uncached()}},
		Metrics:                       server.Options{BindAddress: "0"},
		HealthProbeBindAddress:        ":8081",
		LeaderElection:                true,
		LeaderElectionID:              "aviary-operator",
		LeaderElectionNamespace:       cfg.System,
		LeaderElectionReleaseOnCancel: true,
		// The usual times give one call 5 seconds. A small cluster whose disk is busy, as while a node pulls an image, takes longer, and
		// each lost lease starts the operator again. It gives the lease back when it ends in order, so an upgrade does not wait.
		LeaseDuration: new(90 * time.Second),
		RenewDeadline: new(60 * time.Second),
		RetryPeriod:   new(10 * time.Second),
	})
	if err != nil {
		return err
	}
	if err := mgr.AddHealthzCheck("alive", healthz.Ping); err != nil {
		return err
	}
	server, err := discovery.NewDiscoveryClientForConfigAndClient(rest, mgr.GetHTTPClient())
	if err != nil {
		return err
	}
	version := func(ctx context.Context) (string, error) {
		v, err := server.ServerVersionWithContext(ctx)
		if err != nil {
			return "", err
		}
		return v.GitVersion, nil
	}
	guard := &runs.Guard{Client: mgr.GetClient(), Live: mgr.GetAPIReader(), System: cfg.System, Now: time.Now}
	loops := &runs.Runs{Client: mgr.GetClient(), Live: mgr.GetAPIReader(), Config: cfg, Holds: guard.Check, Version: version, Now: time.Now, Confirm: netcheck.Confirm}
	if err := loops.SetUp(mgr); err != nil {
		return err
	}
	return mgr.Start(ctrl.SetupSignalHandler())
}
