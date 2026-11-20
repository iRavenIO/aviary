//go:build aviary_test && linux

// Command aviary-a1probe is the A1 security test of the guest (amendment
// A1, plan tasks 26 and 31). The integration runner bakes it into a test
// image and runs it as an unprivileged user. It tries to bind each channel
// port, to connect to the host on the channel ports and on the ports of
// spec 14.3, to speak to the guest agent through the local CID and the
// guest's own CID, and to serve the ports of spec 14.3. It prints one line
// per attempt and exits 0 only when every attempt was refused, 1 when one
// reached or served a channel, and 2 when the run shows nothing either way.
//
// It is built only with the tag aviary_test. Product images never carry it.
package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/signal"
	"syscall"

	mdvsock "github.com/mdlayher/vsock"

	"gitlab.com/koushamad/aviary/guest/linux/cmd/aviary-a1probe/probe"
)

// Spec is silent: the guest's CID. Virtualization.framework gives a guest
// CID 3; the probe uses it only when the kernel does not say.
const fallbackCID uint32 = 3

type kernelNet struct{}

func (kernelNet) Listen(cid, port uint32) (net.Listener, error) {
	return mdvsock.ListenContextID(cid, port, nil)
}

func (kernelNet) Dial(ctx context.Context, cid, port uint32) (net.Conn, error) {
	return mdvsock.DialContext(ctx, cid, port, nil)
}

func main() {
	if len(os.Args) > 1 {
		_, _ = fmt.Fprintln(os.Stderr, "usage: aviary-a1probe")
		os.Exit(probe.ExitInconclusive)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)

	id := probe.Identity{UID: os.Geteuid()}
	if b, err := os.ReadFile("/proc/self/status"); err == nil {
		id.CapEff, id.CapKnown = probe.ParseCapEff(string(b))
	}
	var notes []string
	cid, err := mdvsock.ContextID()
	if err != nil {
		cid = fallbackCID
		notes = append(notes, fmt.Sprintf("cannot read the guest's CID (%v); using %d", err, cid))
	}
	notes = append(notes, fmt.Sprintf("the guest's own CID is %d", cid))

	report := probe.Run(ctx, probe.Config{
		Net:      kernelNet{},
		Identity: id,
		OwnCID:   cid,
		Notes:    notes,
		Out:      os.Stdout,
	})
	stop()
	os.Exit(report.Exit())
}
