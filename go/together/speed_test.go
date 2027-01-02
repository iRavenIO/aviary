package together

import (
	"fmt"
	"os"
	"testing"
)

// TestADownload measures how fast a file of 300 MB comes through the three helpers, the keeper and the link, and how much of the
// processor each used. It judges nothing: the speed of a shared machine is no answer about a change.
func TestADownload(t *testing.T) {
	if os.Getenv("AVIARY_TIMING") == "" {
		t.Skip("it runs with AVIARY_TIMING=1")
	}
	p := begin(t, map[string]any{"run.network.mode": "allowlist", "run.network.allow": []string{listed}}, "download", listed)
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	var bytes, seconds float64
	out := read(t, p.folder+"/log/stdout")
	if _, err := fmt.Sscan(out, &bytes, &seconds); err != nil || bytes != 300<<20 {
		t.Fatalf("the download gave %q", out)
	}
	t.Logf("%.0f MB in %.1f s, %.0f MB/s", bytes/1e6, seconds, bytes/1e6/seconds)
	for _, h := range append(p.helpers, p.keeper) {
		h.ends()
		s := h.cmd.ProcessState
		t.Logf("%s used the processor for %.1f s", h.name, (s.UserTime() + s.SystemTime()).Seconds())
	}
}
