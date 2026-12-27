package wire

import (
	"fmt"
	"testing"
)

// The list of what no exception opens has one address for each node, so a large cluster needs many. The longest list
// still goes in one frame.
func TestTheLongestClosedList(t *testing.T) {
	m := InjectorConfig{Exceptions: []Exception{{Host: "db.team.svc", Port: 80}}}
	for i := range MaxClosed {
		m.Closed = append(m.Closed, fmt.Sprintf("fd00:1234:5678:9abc:def0:1234:5678:%04x/128", i))
	}
	b, err := Encode(m)
	if err != nil || len(b) > MaxFrameBytes {
		t.Fatal(len(b), err)
	}
	m.Closed = append(m.Closed, "10.0.0.1/32")
	if _, err := Encode(m); err == nil || MaxClosed != 8192 {
		t.Error("one entry over the limit was taken")
	}
}
