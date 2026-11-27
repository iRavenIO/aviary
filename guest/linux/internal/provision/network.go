package provision

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Defaults of Network.
const (
	// NetworkTimeout is how long a build waits for a default route.
	NetworkTimeout = 20 * time.Second
	// NetworkInterval is the time between two looks at the routing table.
	NetworkInterval = 100 * time.Millisecond
)

// Network waits for the VM's network before the first build step.
//
// The guest starts early in the boot and the host sends the first step about
// two seconds later. DHCP on the build network may not have answered by
// then, and a step that needs a download would fail on name resolution
// (found at approval point B3, 27 November 2026).
type Network struct {
	// Root stands for "/": "/" in the guest, a temporary folder in tests.
	Root string
	// Timeout bounds the wait. Zero means NetworkTimeout.
	Timeout time.Duration
	// Interval is the time between two looks. Zero means NetworkInterval.
	Interval time.Duration
}

// Wait returns nil once the IPv4 routing table has a default route, and an
// error when none shows up within the timeout or ctx ends first. The caller
// decides what a missing route means: a build with no network step can still
// succeed.
func (n *Network) Wait(ctx context.Context) error {
	timeout, interval := n.Timeout, n.Interval
	if timeout <= 0 {
		timeout = NetworkTimeout
	}
	if interval <= 0 {
		interval = NetworkInterval
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	tick := time.NewTicker(interval)
	defer tick.Stop()
	for {
		if n.hasDefaultRoute() {
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("provision: no default route after %s", timeout)
		case <-tick.C:
		}
	}
}

// hasDefaultRoute reads /proc/net/route: one header line, then one route per
// line with the fields Iface, Destination, Gateway, Flags, RefCnt, Use,
// Metric, Mask. A default route has destination and mask zero and the flag
// RTF_UP (bit 0).
func (n *Network) hasDefaultRoute() bool {
	root := n.Root
	if root == "" {
		root = "/"
	}
	f, err := os.Open(filepath.Join(root, "proc/net/route"))
	if err != nil {
		return false
	}
	defer func() { _ = f.Close() }()
	lines := bufio.NewScanner(f)
	lines.Scan() // the header
	for lines.Scan() {
		fields := strings.Fields(lines.Text())
		if len(fields) < 8 || fields[1] != "00000000" || fields[7] != "00000000" {
			continue
		}
		if len(fields[3]) > 0 && strings.ContainsAny(fields[3][len(fields[3])-1:], "13579BDFbdf") {
			return true
		}
	}
	return false
}
