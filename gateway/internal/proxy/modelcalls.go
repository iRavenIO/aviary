package proxy

import (
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// modelCalls counts the calls of the run to a model. All programs of a run share it, and it lives as long as the run does:
// a run whose gateway ends is over.
type modelCalls struct {
	limit, used atomic.Int64 // limit 0: none
	told        sync.Once
	ceiling     sync.Once // a model gateway refused a call because of a ceiling
}

// take counts one more call, and is false when the run has made all that it may.
func (c *modelCalls) take() bool {
	for {
		used := c.used.Load()
		if used >= c.limit.Load() {
			return false
		}
		if c.used.CompareAndSwap(used, used+1) {
			return true
		}
	}
}

// takeModelCall counts a request that is about to go to a model. At the limit it answers the request itself, says so once
// and returns false. Every request that would leave counts, also one that is tried again or ends in an error.
func (ex *exchange) takeModelCall() bool {
	c, req := &ex.st.s.calls, ex.req
	limit := c.limit.Load()
	if limit == 0 {
		return true
	}
	path := strings.TrimRight(strings.ReplaceAll(req.Path, "%2F", "/"), "/")
	known := decoderMakers[ex.d.Schema] != nil || slices.Contains(modelPaths[strings.ToLower(ex.rec.Host)], path)
	switch {
	case !known || req.Method != http.MethodPost && req.WebSocket == nil:
		return true
	case req.WebSocket != nil:
		ex.block(http.StatusForbidden, "Aviary blocked this connection to a model: this run has a limit on its model calls, and they cannot be counted in a WebSocket.\n",
			"run.maxModelCalls: calls in a WebSocket cannot be counted")
		return false
	case c.take():
		return true
	}
	ex.block(http.StatusForbidden, fmt.Sprintf("Aviary blocked this model API request: the run reached its limit of %d model calls (run.maxModelCalls).\n", limit),
		fmt.Sprintf("run.maxModelCalls: the limit of %d model calls is reached", limit))
	c.told.Do(func() { ex.st.s.record(wire.ModelCallLimit{Limit: int(limit)}) })
	return false
}
