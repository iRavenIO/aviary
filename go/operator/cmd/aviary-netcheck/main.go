// aviary-netcheck says at install whether a cluster enforces NetworkPolicy.
//
//	aviary-netcheck listen          the pod that is asked
//	aviary-netcheck check <host>    the pod that asks; it fails when a rule does not hold
package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"github.com/iRavenIO/aviary/go/operator/netcheck"
)

// version is set by the build from the tag (images/services.Dockerfile).
var version = "0.0.0"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("aviary-netcheck", version)
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	err := errors.New("usage: aviary-netcheck listen | check <host>")
	switch {
	case len(os.Args) == 2 && os.Args[1] == "listen":
		err = netcheck.Listen(ctx, "")
	case len(os.Args) == 3 && os.Args[1] == "check":
		if err = (netcheck.Check{Host: os.Args[2]}).Run(ctx); err == nil {
			fmt.Println("NetworkPolicy is enforced.")
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "aviary-netcheck:", err)
		os.Exit(1)
	}
}
