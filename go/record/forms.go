package record

import (
	"slices"
	"strings"
)

// The range of heartbeatSeconds on a start marker.
const (
	minHeartbeat = 15
	maxHeartbeat = 600
)

// Policy names the policy document of a run on its start marker.
type Policy struct {
	ID, Version, Source string
	// SHA384 is the digest of the document in 96 hex digits, with no name of the algorithm.
	SHA384 string
}

// Start is what a start marker says.
type Start struct {
	// HeartbeatSeconds is the time between two heartbeats, from 15 to 600.
	HeartbeatSeconds int64
	// Policy of the run. Nil with NoPolicy: the run has none. Nil without it: not known.
	Policy   *Policy
	NoPolicy bool
}

// StartAttrs gives the attributes of the start marker. A marker is an Event of the kind lifecycle,
// the origin host.vm, the trust host and the outcome ok (section 6.2 of the contract).
func StartAttrs(s Start) Value {
	policy := Value{}
	switch {
	case s.Policy != nil:
		policy = ObjectValue(Field("id", TextValue(s.Policy.ID)),
			Field("version", TextValue(s.Policy.Version)),
			Field("source", TextValue(s.Policy.Source)),
			Field("sha384", TextValue(s.Policy.SHA384)))
	case s.NoPolicy:
		policy = TextValue("none")
	}
	return ObjectValue(Field("marker", TextValue("start")), Field("state", TextValue("running")),
		Field("clock", TextValue("host-realtime")),
		Field("heartbeatSeconds", WholeValue(s.HeartbeatSeconds)), Field("policy", policy))
}

// HeartbeatAttrs gives the attributes of a heartbeat.
func HeartbeatAttrs() Value { return ObjectValue(Field("marker", TextValue("heartbeat"))) }

// EndAttrs gives the attributes of the end marker. state is completed, failed or interrupted;
// timeLimit says that the time limit ended the run.
func EndAttrs(state string, timeLimit bool) Value {
	reason := ""
	if timeLimit {
		reason = "time_limit"
	}
	return endAttrs(state, reason)
}

func endAttrs(state, reason string) Value {
	written := Value{}
	if reason != "" {
		written = TextValue(strings.ReplaceAll(reason, "_", "-"))
	}
	return ObjectValue(
		Field("marker", TextValue("end")), Field("state", TextValue(state)), Field("reason", written))
}

// IsEndReason says whether a run can end for this reason. They are those of the run API, and a cluster writes them. The
// log has them with a hyphen, as `time-limit`, which is the only one that a Mac writes.
func IsEndReason(reason string) bool {
	switch reason {
	case "exited", "paused", "stopped", "time_limit", "model_call_limit", "model_gateway_ceiling", "idle", "keeper_lost", "not_supplied", "not_started", "machine_lost":
		return true
	}
	return false
}

// SealUnavailableAttrs gives the attributes of the system record that says a seal could not be made.
func SealUnavailableAttrs(reason string) Value {
	return ObjectValue(Field("sealUnavailable", BoolValue(true)), Field("reason", TextValue(reason)))
}

var lossKinds = []string{"queue", "row", "blob", "capture", "drop-kinds", "unbound", "batch", "event"}

// Loss says that records were lost, as section 6.1 of the contract asks for.
type Loss struct {
	// What was lost: queue, row, blob, capture, drop-kinds, unbound, batch or event.
	What         string
	Count        int64
	FromTs, ToTs int64
	Reason       string
}

// Apply puts the loss into an event: its kind, trust, outcome, times and attributes.
func (l Loss) Apply(e *Event) {
	to := l.ToTs
	e.Kind, e.Trust, e.Outcome, e.Ts, e.EndTs = kindLoss, trustHost, outcomeError, l.FromTs, &to
	e.Attrs = ObjectValue(Field("what", TextValue(l.What)), Field("count", WholeValue(l.Count)),
		Field("fromTs", WholeValue(l.FromTs)), Field("toTs", WholeValue(l.ToTs)),
		Field("reason", TextValue(l.Reason)))
}

// checkForm refuses a loss or a marker in a form that a verifier would call a fault or not see.
func (e Event) checkForm() error {
	if e.Kind == kindLoss && !e.wholeLoss() {
		return refuse("a loss has its five attributes, the trust host and the times of its attributes")
	}
	if e.Kind != kindLifecycle || e.Trust != trustHost {
		return nil
	}
	marker := e.Attrs.Get("marker")
	if marker.kind == Absent || marker.kind == Null {
		return nil
	}
	if e.Origin != originHostVM {
		return refuse("a marker has the origin %s", originHostVM)
	}
	switch text, _ := marker.Text(); text {
	case "start":
		beat := e.Attrs.Get("heartbeatSeconds")
		if beat.kind != Absent && !validHeartbeat(beat) {
			return refuse("heartbeatSeconds is not %d to %d", minHeartbeat, maxHeartbeat)
		}
	case "heartbeat", "sleep", "wake":
	case "end":
		state, _ := e.Attrs.Get("state").Text()
		if !slices.Contains([]string{"completed", "failed", "interrupted"}, state) {
			return refuse("an end marker has no such state: %q", state)
		}
	default:
		return refuse("no such marker")
	}
	return nil
}

func validHeartbeat(v Value) bool {
	seconds, ok := v.Whole()
	return ok && seconds >= minHeartbeat && seconds <= maxHeartbeat
}

func (e Event) wholeLoss() bool {
	what, _ := e.Attrs.Get("what").Text()
	reason, _ := e.Attrs.Get("reason").Text()
	count, _ := e.Attrs.Get("count").Whole()
	from, hasFrom := e.Attrs.Get("fromTs").Whole()
	to, hasTo := e.Attrs.Get("toTs").Whole()
	return e.Trust == trustHost && e.Outcome == outcomeError && len(e.Attrs.Members()) == 5 &&
		slices.Contains(lossKinds, what) && reason != "" && count >= 1 &&
		hasFrom && hasTo && from >= 0 && from <= to && e.Ts == from && e.EndTs != nil && *e.EndTs == to
}
