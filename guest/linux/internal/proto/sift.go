package proto

import (
	_ "embed"
	"encoding/json"
	"slices"
)

// SiftReport carries the sums of Sift's reports of one rule (guest protocol 15). The hook of the agent sends one datagram per sifted
// call to the guest agent; the guest agent checks it, adds it up and passes the sum on,
// unasked, at a bounded rate. Every number comes from the agent's side of the VM: the
// host shows it as such and uses it for nothing else.
type SiftReport struct {
	// Rule is one of SiftRules.
	Rule string
	// Calls is the number of sifted calls summed here, at least 1.
	Calls        int64
	BytesIn      int64
	BytesOut     int64
	LinesLeftOut int64
}

// Bounds of a Sift report. Every number here; the Swift side (SiftReport in
// AviaryKit) mirrors them.
const (
	// SiftDatagramBytes is the longest datagram the hook sends and the guest agent reads.
	SiftDatagramBytes = 512
	// SiftBytesMax bounds bytes in (and so bytes out) of one call: 16 MiB.
	SiftBytesMax = 16 << 20
	// SiftLinesMax bounds the lines one call leaves out.
	SiftLinesMax = 16 << 20
	// SiftCallsMax bounds the calls one message sums. A sum that would pass it saturates.
	SiftCallsMax = 1_000_000
)

//go:embed siftrules.json
var siftRulesJSON []byte

// SiftRules are the rule ids a report may name: the rules of the rules folder
// (internal/sift/rules), and "cap", "generic" and "repeat". The list is the fixture
// siftrules.json, which the Swift side compares with its own list and a Go test compares
// with the rules folder.
var SiftRules = func() []string {
	var names []string
	if err := json.Unmarshal(siftRulesJSON, &names); err != nil {
		panic("proto: siftrules.json: " + err.Error())
	}
	return names
}()

// IsSiftRule reports whether s is one of SiftRules.
func IsSiftRule(s string) bool { return slices.Contains(SiftRules, s) }

func (SiftReport) Type() string  { return "siftReport" }
func (SiftReport) guestControl() {}

func (m SiftReport) members() map[string]value {
	return map[string]value{
		"rule":         stringValue(m.Rule),
		"calls":        intValue(m.Calls),
		"bytesIn":      intValue(m.BytesIn),
		"bytesOut":     intValue(m.BytesOut),
		"linesLeftOut": intValue(m.LinesLeftOut),
	}
}

// Validate refuses an unknown rule and any number outside its bounds:
// 1 <= calls <= SiftCallsMax, 0 <= bytesOut <= bytesIn <= calls*SiftBytesMax and
// 0 <= linesLeftOut <= calls*SiftLinesMax.
func (m SiftReport) Validate() error {
	switch {
	case !IsSiftRule(m.Rule):
		return refuse(contextGuestControl, "unknown sift rule %s", quoted(m.Rule))
	case m.Calls < 1 || m.Calls > SiftCallsMax:
		return refuse(contextGuestControl, "sift calls %d out of range", m.Calls)
	case m.BytesIn < 0 || m.BytesIn > m.Calls*SiftBytesMax:
		return refuse(contextGuestControl, "sift bytesIn %d out of range", m.BytesIn)
	case m.BytesOut < 0 || m.BytesOut > m.BytesIn:
		return refuse(contextGuestControl, "sift bytesOut %d out of range", m.BytesOut)
	case m.LinesLeftOut < 0 || m.LinesLeftOut > m.Calls*SiftLinesMax:
		return refuse(contextGuestControl, "sift linesLeftOut %d out of range", m.LinesLeftOut)
	}
	return nil
}

func decodeSiftReport(members map[string]value, typ string) (GuestControl, error) {
	f := newFields(members, typ, "rule", "calls", "bytesIn", "bytesOut", "linesLeftOut")
	m := SiftReport{
		Rule:         f.string("rule"),
		Calls:        f.integer("calls"),
		BytesIn:      f.integer("bytesIn"),
		BytesOut:     f.integer("bytesOut"),
		LinesLeftOut: f.integer("linesLeftOut"),
	}
	return m, f.err
}
