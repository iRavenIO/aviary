// Package siftreport is the report of one sifted call: the hook
// of the agent (hook sift, aviary-sift run) sends it as one datagram to the guest agent, which
// reads it with Parse. Both sides use this package, so the format lives in one place.
package siftreport

import (
	"bytes"
	"encoding/json"
	"net"
	"time"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

const (
	// Socket is the datagram socket the guest agent reads the reports from. It sits beside
	// the socket of report-mode and is owned by the agent's user. The path.
	Socket = "/run/aviary-guest/sift.sock"
	// sendWait bounds the send, so a full socket never holds the agent up.
	sendWait = 20 * time.Millisecond
)

// Report is one sifted call.
type Report struct {
	// Rule is one of proto.SiftRules.
	Rule         string `json:"rule"`
	BytesIn      int64  `json:"bytesIn"`
	BytesOut     int64  `json:"bytesOut"`
	LinesLeftOut int64  `json:"linesLeftOut"`
}

// RuleOf names the rule a report carries: rule when it is on the list and is not one of the
// fixed names, else "cap" for a call that got the cap only, else "generic".
func RuleOf(rule string, capOnly bool) string {
	switch {
	case rule != "" && rule != "cap" && rule != "generic" && rule != "repeat" &&
		proto.IsSiftRule(rule):
		return rule
	case capOnly:
		return "cap"
	default:
		return "generic"
	}
}

// clamped puts every number inside the bounds Parse accepts, so a report is never refused
// for an edge of the engine (an output that grew by the recall line, say).
func (r Report) clamped() Report {
	limit := func(n, hi int64) int64 { return max(0, min(n, hi)) }
	r.BytesIn = limit(r.BytesIn, proto.SiftBytesMax)
	r.BytesOut = limit(r.BytesOut, r.BytesIn)
	r.LinesLeftOut = limit(r.LinesLeftOut, proto.SiftLinesMax)
	return r
}

// Encode returns the datagram of r, its numbers clamped. A rule off the list becomes
// "generic".
func Encode(r Report) []byte {
	if !proto.IsSiftRule(r.Rule) {
		r.Rule = "generic"
	}
	data, err := json.Marshal(r.clamped())
	if err != nil || len(data) > proto.SiftDatagramBytes {
		return nil
	}
	return data
}

// Send sends r as one datagram to socket, bounded by sendWait. It never fails and never
// panics: a missing socket, a full one or any error means the report is lost, and the hook
// goes on as before.
func Send(socket string, r Report) {
	defer func() { _ = recover() }()
	data := Encode(r)
	if data == nil || socket == "" {
		return
	}
	conn, err := net.DialTimeout("unixgram", socket, sendWait)
	if err != nil {
		return
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetWriteDeadline(time.Now().Add(sendWait))
	_, _ = conn.Write(data)
}

// Parse reads one datagram: a JSON object of exactly the four keys of Report, with a rule
// on the list and 0 <= bytesOut <= bytesIn <= proto.SiftBytesMax and
// 0 <= linesLeftOut <= proto.SiftLinesMax. Anything else is refused. The result counts one
// call.
func Parse(data []byte) (proto.SiftReport, bool) {
	if len(data) == 0 || len(data) > proto.SiftDatagramBytes || !utf8.Valid(data) {
		return proto.SiftReport{}, false
	}
	// Keys are matched exactly: encoding/json would match a struct field without regard to
	// case.
	var in map[string]json.RawMessage
	if err := json.Unmarshal(data, &in); err != nil || len(in) != 4 {
		return proto.SiftReport{}, false
	}
	var r Report
	for key, dst := range map[string]any{
		"rule": &r.Rule, "bytesIn": &r.BytesIn, "bytesOut": &r.BytesOut,
		"linesLeftOut": &r.LinesLeftOut,
	} {
		raw, ok := in[key]
		// A number must be a plain integer: 1e3 and 1.0 are refused, and so is null.
		if !ok || bytes.Equal(raw, []byte("null")) ||
			(key != "rule" && bytes.ContainsAny(raw, ".eE")) {
			return proto.SiftReport{}, false
		}
		if err := json.Unmarshal(raw, dst); err != nil {
			return proto.SiftReport{}, false
		}
	}
	if r.BytesIn > proto.SiftBytesMax || r.LinesLeftOut > proto.SiftLinesMax {
		return proto.SiftReport{}, false
	}
	m := proto.SiftReport{
		Rule: r.Rule, Calls: 1, BytesIn: r.BytesIn, BytesOut: r.BytesOut,
		LinesLeftOut: r.LinesLeftOut,
	}
	if m.Validate() != nil {
		return proto.SiftReport{}, false
	}
	return m, true
}
