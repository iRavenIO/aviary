package session

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"unicode/utf16"

	"github.com/iRavenIO/aviary/go/record"
)

type actorText struct {
	Kind      string `json:"kind"`
	ID        string `json:"id,omitempty"`
	VouchedBy string `json:"vouched_by"`
	VoucherID string `json:"voucher_id,omitempty"`
}

// ActorText gives an actor for [ActorHeader]. A header has ASCII alone, so every other character of a name is escaped.
func ActorText(a record.Actor) string {
	text, _ := json.Marshal(actorText(a)) // four strings cannot fail
	var out strings.Builder
	for _, r := range string(text) {
		if r < 0x7f {
			out.WriteRune(r)
			continue
		}
		for _, unit := range utf16.Encode([]rune{r}) {
			fmt.Fprintf(&out, "\\u%04x", unit)
		}
	}
	return out.String()
}

// ActorOf reads what [ActorText] gave. Whoever calls it knows that the core wrote it.
func ActorOf(text string) (record.Actor, error) {
	var a actorText
	d := json.NewDecoder(strings.NewReader(text))
	d.DisallowUnknownFields()
	if err := d.Decode(&a); err != nil || d.More() {
		return record.Actor{}, errors.New("session: the header with the caller cannot be read")
	}
	return record.Actor(a), record.Actor(a).Check()
}
