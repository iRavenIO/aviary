package inject

import (
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// TestFallbackSharesTheTimeLimit: the dial limit and the handshake limit
// each bound all attempts together. An attempt that uses up a limit
// ends the request; the next address is never tried. The limits are
// lowered so the test is quick; the fake attempts never end by themselves,
// so the result does not depend on load.
func TestFallbackSharesTheTimeLimit(t *testing.T) {
	for name, c := range map[string]struct {
		act, reason string
	}{
		"dial":      {actHang, ReasonUpstreamDial},
		"handshake": {actSilent, ReasonUpstreamTLS},
	} {
		t.Run(name, func(t *testing.T) {
			e, f := fallbackEnv(t, map[string]string{v4First: c.act, v4Second: actServe}, v4First, v4Second)
			e.srv.dialTimeout = 200 * time.Millisecond
			e.srv.handshakeTimeout = 200 * time.Millisecond
			e.start(wire.ModeAllowlist)
			out := e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)
			if status(t, out) != 502 || !strings.Contains(out, c.reason) {
				t.Fatalf("answer %q", out)
			}
			_ = oneRecord(t, e)
			if dials, _ := f.seen(); !slices.Equal(dials, []string{v4First}) {
				t.Fatalf("an attempt after the limit: dials %v", dials)
			}
		})
	}
}
