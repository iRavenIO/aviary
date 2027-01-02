// Command provider is the stand-in of the models for a program outside the gateway. A test starts it beside a client that makes the
// calls of a run with the sign-in of its own machine: HTTPS_PROXY names it, and SSL_CERT_FILE its certificate. No image has it.
package main

import (
	"flag"
	"fmt"
	"log/slog"
	"net"
	"os"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/standin"
)

func main() {
	address := flag.String("listen", "127.0.0.1:0", "the address")
	accept := flag.String("accept", "", "a file with the sign-ins that it accepts, one on a line, read at each call")
	to := flag.String("certificate", "", "where its certificate goes")
	flag.Parse()
	if err := serve(*address, *accept, *to); err != nil {
		fmt.Fprintln(os.Stderr, "provider:", err)
		os.Exit(1)
	}
}

func serve(address, accept, to string) error {
	l, err := net.Listen("tcp", address)
	if err != nil {
		return err
	}
	f, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600) //nolint:gosec // a test names it
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	return standin.Provider(slog.New(slog.NewJSONHandler(os.Stdout, nil)), l, func() []string {
		text, _ := os.ReadFile(accept) //nolint:gosec // a test names it
		return strings.Split(strings.TrimSpace(string(text)), "\n")
	}, f)
}
