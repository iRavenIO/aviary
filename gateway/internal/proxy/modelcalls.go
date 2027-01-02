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

// modelPaths are the paths on which a model answers, by the host of its provider. A count of tokens is not one. They count
// whatever rule let the request pass, so a rule of the person's own does not lift the limit.
var modelPaths = map[string][]string{
	"api.anthropic.com": {"/v1/messages", "/v1/messages/batches", "/v1/complete"},
	"api.openai.com":    {"/v1/responses", "/v1/chat/completions", "/v1/completions", "/v1/batches"},
	"chatgpt.com":       {"/backend-api/codex/responses"},
}

// modelCalls counts the calls of the run to a model. All programs of a run share it, and it lives as long as the run does:
// a run whose gateway ends is over.
type modelCalls struct {
	limit, used atomic.Int64 // limit 0: none
	told        sync.Once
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
	known := ex.d.Schema != "" || slices.Contains(modelPaths[strings.ToLower(ex.rec.Host)], path)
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
