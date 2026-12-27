package proto

import (
	"errors"
	"testing"
)

func TestSiftReportRoundTrip(t *testing.T) {
	m := SiftReport{Rule: "go-test", Calls: 3, BytesIn: 300, BytesOut: 30, LinesLeftOut: 12}
	data, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	got, err := DecodeGuestControl(data)
	if err != nil || got != m {
		t.Fatalf("decoded %+v, %v", got, err)
	}
}

// Negative: an unknown rule, zero calls, negative and huge numbers, bytesOut above bytesIn and
// lines above their bound are refused, both by Validate and by the decoder.
func TestSiftReportRefusesBadValues(t *testing.T) {
	ok := SiftReport{Rule: "go-test", Calls: 1, BytesIn: 10, BytesOut: 5, LinesLeftOut: 1}
	bad := map[string]func(*SiftReport){
		"unknown rule":   func(m *SiftReport) { m.Rule = "rm" },
		"empty rule":     func(m *SiftReport) { m.Rule = "" },
		"zero calls":     func(m *SiftReport) { m.Calls = 0 },
		"too many calls": func(m *SiftReport) { m.Calls = SiftCallsMax + 1 },
		"negative in":    func(m *SiftReport) { m.BytesIn = -1 },
		"huge in":        func(m *SiftReport) { m.BytesIn = SiftBytesMax + 1 },
		"negative out":   func(m *SiftReport) { m.BytesOut = -1 },
		"out above in":   func(m *SiftReport) { m.BytesOut = 11 },
		"negative lines": func(m *SiftReport) { m.LinesLeftOut = -1 },
		"too many lines": func(m *SiftReport) { m.LinesLeftOut = SiftLinesMax + 1 },
	}
	for what, change := range bad {
		m := ok
		change(&m)
		refusedMessage(t, m, what)
	}
	for what, payload := range map[string]string{
		"unknown rule": `{"type":"siftReport","rule":"rm","calls":1,"bytesIn":1,"bytesOut":0,"linesLeftOut":0}`,
		"out above in": `{"type":"siftReport","rule":"ls","calls":1,"bytesIn":1,"bytesOut":2,"linesLeftOut":0}`,
		"extra key":    `{"type":"siftReport","rule":"ls","calls":1,"bytesIn":1,"bytesOut":0,"linesLeftOut":0,"x":1}`,
		"missing key":  `{"type":"siftReport","rule":"ls","calls":1,"bytesIn":1,"bytesOut":0}`,
		"string count": `{"type":"siftReport","rule":"ls","calls":"1","bytesIn":1,"bytesOut":0,"linesLeftOut":0}`,
	} {
		var me *MessageError
		if _, err := DecodeGuestControl([]byte(payload)); !errors.As(err, &me) {
			t.Errorf("%s: decoded with %v", what, err)
		}
	}
}
