// aviary-relay passes the sessions of clients to the keepers and the core of a cluster.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"syscall"

	"github.com/iRavenIO/aviary/go/operator/relay"
)

func options(args []string) (string, *relay.Relay, error) {
	flag := flag.NewFlagSet("aviary-relay", flag.ContinueOnError)
	listen := flag.String("listen", ":8080", "the address to answer on")
	system := flag.String("system-namespace", "aviary-system", "the namespace of the core")
	most := flag.Int("connections", 1000, "how many connections at once")
	each := flag.Int("connections-each", 64, "how many connections to one run at once")
	client := flag.Int("connections-client", 16, "how many connections of one client address at once")
	var from []netip.Prefix
	flag.Func("client-range", "from where the proxy of the API server comes (repeat); others are refused", func(s string) error {
		p, err := netip.ParsePrefix(s)
		from = append(from, p.Masked())
		return err
	})
	if err := flag.Parse(args); err != nil {
		return "", nil, err
	}
	if len(from) == 0 {
		return "", nil, errors.New("--client-range is missing")
	}
	return *listen, &relay.Relay{System: *system, Most: *most, MostEach: *each, MostClient: *client, From: from}, nil
}

// version is set by the build from the tag (images/services.Dockerfile).
var version = "0.0.0"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("aviary-relay", version)
		return
	}
	listen, r, err := options(os.Args[1:])
	if err != nil {
		fmt.Fprintln(os.Stderr, "aviary-relay:", err)
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	l, err := net.Listen("tcp", listen)
	if err == nil {
		err = r.Serve(ctx, l)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "aviary-relay:", err)
		os.Exit(1)
	}
}
