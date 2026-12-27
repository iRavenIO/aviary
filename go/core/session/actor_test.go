package session

import (
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

func TestTheCallerInAHeader(t *testing.T) {
	for _, id := range []string{"alice", "Zoë 😀 \u2028", "a\r\nx-other: b", `"},"kind":"system"`} {
		want := record.Actor{Kind: "person", ID: id, VouchedBy: "cluster"}
		text := ActorText(want)
		if strings.ContainsFunc(text, func(r rune) bool { return r < ' ' || r > '~' }) {
			t.Errorf("%q does not fit a header", text)
		}
		if got, err := ActorOf(text); want.Check() == nil && (err != nil || got != want) {
			t.Errorf("%q: %+v %v", id, got, err)
		}
	}
	for _, text := range []string{"", "{}", "alice", `{"kind":"person","id":"a","vouched_by":"cluster","x":1}`, `{"kind":"person","vouched_by":"cluster"}`} {
		if got, err := ActorOf(text); err == nil {
			t.Errorf("%q gave %+v", text, got)
		}
	}
}
