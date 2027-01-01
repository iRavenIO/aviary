package provision

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const routeHeader = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n"

func writeRoutes(t *testing.T, root, routes string) {
	t.Helper()
	dir := filepath.Join(root, "proc/net")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	tmp := filepath.Join(dir, "route.tmp")
	if err := os.WriteFile(tmp, []byte(routeHeader+routes), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(tmp, filepath.Join(dir, "route")); err != nil {
		t.Fatal(err)
	}
}

func TestNetworkWaitReturnsWhenADefaultRouteIsThere(t *testing.T) {
	root := t.TempDir()
	writeRoutes(t, root, "enp0s1\t00000000\t017FA8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n")
	n := &Network{Root: root, Timeout: time.Second, Interval: time.Millisecond}
	if err := n.Wait(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestNetworkWaitSeesARouteThatComesLater(t *testing.T) {
	root := t.TempDir()
	writeRoutes(t, root, "enp0s1\t007FA8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0\n")
	go func() {
		time.Sleep(30 * time.Millisecond)
		writeRoutes(t, root, "enp0s1\t00000000\t017FA8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n")
	}()
	n := &Network{Root: root, Timeout: 5 * time.Second, Interval: time.Millisecond}
	if err := n.Wait(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestNetworkWaitGivesUp(t *testing.T) {
	cases := map[string]string{
		"no file":              "",
		"only a link route":    "enp0s1\t007FA8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0\n",
		"a route that is down": "enp0s1\t00000000\t017FA8C0\t0002\t0\t0\t100\t00000000\t0\t0\t0\n",
		"a short line":         "enp0s1\t00000000\n",
	}
	for name, routes := range cases {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			if name != "no file" {
				writeRoutes(t, root, routes)
			}
			n := &Network{Root: root, Timeout: 20 * time.Millisecond, Interval: time.Millisecond}
			if err := n.Wait(context.Background()); err == nil {
				t.Fatal("Wait returned nil with no default route")
			}
		})
	}
}

func TestNetworkWaitEndsWithItsContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	n := &Network{Root: t.TempDir(), Timeout: 10 * time.Minute, Interval: time.Millisecond}
	start := time.Now()
	if err := n.Wait(ctx); err == nil {
		t.Fatal("Wait returned nil")
	}
	if time.Since(start) > time.Minute {
		t.Fatal("Wait did not end with its context")
	}
}
