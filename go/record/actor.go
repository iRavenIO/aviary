package record

import (
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

// maxActorID is the most bytes of an id of an actor or of a voucher.
const maxActorID = 512

// Actor says who caused an event, as the voucher named him (section 5 of the contract).
type Actor struct {
	// Kind is "person", "key", "program" or "system".
	Kind string
	// ID is there for a person and a key, and for nobody else.
	ID string
	// VouchedBy is "mac", "cluster" or "odin".
	VouchedBy string
	// VoucherID names the Odin installation. It is there with "odin" and with nobody else.
	VoucherID string
}

// Check says why an actor cannot be written. An id is never cut: the call is refused, because an
// act whose author cannot be written must not happen.
func (a Actor) Check() error {
	switch a.Kind {
	case "person", "key":
		if err := checkActorID("id", a.ID); err != nil {
			return err
		}
	case "program", "system":
		if a.ID != "" {
			return refuse("an actor of the kind %q has no id", a.Kind)
		}
	default:
		return refuse("no such kind of actor: %q", a.Kind)
	}
	switch a.VouchedBy {
	case "odin":
		return checkActorID("voucher_id", a.VoucherID)
	case "mac", "cluster":
		if a.VoucherID != "" {
			return refuse("only odin has a voucher_id")
		}
		return nil
	}
	return refuse("nobody vouches as %q", a.VouchedBy)
}

func checkActorID(name, id string) error {
	if id == "" || len(id) > maxActorID || !utf8.ValidString(id) ||
		strings.ContainsFunc(id, func(c rune) bool { return c < 0x20 || c == 0x7F }) {
		return refuse("%s of the actor is not 1 to %d bytes of text", name, maxActorID)
	}
	return nil
}

func (a Actor) value() Value {
	members := []Member{Field("kind", TextValue(a.Kind)), Field("vouched_by", TextValue(a.VouchedBy))}
	if a.ID != "" {
		members = append(members, Field("id", TextValue(a.ID)))
	}
	if a.VoucherID != "" {
		members = append(members, Field("voucher_id", TextValue(a.VoucherID)))
	}
	return ObjectValue(members...)
}

// ActorState is what a record says about its actor. No state is a fault.
type ActorState uint8

const (
	// ActorNotRecorded is a record without an actor, or one that the host did not observe.
	ActorNotRecorded ActorState = iota
	// ActorUnknown is a form, a kind or a voucher that this version does not know.
	ActorUnknown
	// ActorKnown is an actor that can be shown.
	ActorKnown
)

// Actor reads who caused the event. It never guesses: only ActorKnown comes with an actor.
func (r Record) Actor() (Actor, ActorState) {
	value := r.members.Get("actor")
	if value.kind == Absent || !r.fromHost() {
		return Actor{}, ActorNotRecorded
	}
	var actor Actor
	if value.kind != Object {
		return Actor{}, ActorUnknown
	}
	for _, member := range value.inner.members {
		text, ok := member.Value.Text()
		if !ok || text == "" {
			return Actor{}, ActorUnknown
		}
		switch member.Name {
		case "kind":
			actor.Kind = text
		case "id":
			actor.ID = text
		case "vouched_by":
			actor.VouchedBy = text
		case "voucher_id":
			actor.VoucherID = text
		default:
			return Actor{}, ActorUnknown
		}
	}
	if actor.Check() != nil {
		return Actor{}, ActorUnknown
	}
	return actor, ActorKnown
}

// ShowActor gives the text a person reads for the actor of the record.
func (r Record) ShowActor() string {
	actor, state := r.Actor()
	switch state {
	case ActorNotRecorded:
		return "not recorded"
	case ActorKnown:
		return actor.String()
	}
	return "not known to this version"
}

// String is the text a person reads. The characters of an id that can mislead the eye are escapes.
func (a Actor) String() string {
	who := "Aviary"
	switch a.Kind {
	case "person":
		who = Show(a.ID)
	case "key":
		who = "the key " + Show(a.ID)
	case "program":
		who = "the program in the run"
	}
	switch a.VouchedBy {
	case "mac":
		return who + ", says this Mac"
	case "cluster":
		return who + ", says the cluster"
	}
	return who + ", says Odin " + Show(a.VoucherID)
}

// Show gives the text with every control, format and direction character (the Unicode categories Cc
// and Cf) and the two separators U+2028 and U+2029 as an escape, for example \u{202E}. It is for
// display only. A program that shows a text of a stranger wants [Quote].
func Show(text string) string {
	var out strings.Builder
	for _, char := range text {
		if unicode.In(char, unicode.Cc, unicode.Cf, unicode.Zl, unicode.Zp) {
			fmt.Fprintf(&out, `\u{%X}`, char)
		} else {
			out.WriteRune(char)
		}
	}
	return out.String()
}

// quoteLimit is how many code points of a text of a stranger are shown.
const quoteLimit = 64

// Quote gives a text that a stranger wrote in the form in which a person may see it: in quotes, with
// the escapes of [Show], and cut at 64 code points with the number of the others after the quotes. A quote or a backslash
// inside has a backslash in front. So the text cannot look like a part of an answer around it, and it
// cannot push the answer off the screen.
func Quote(text string) string {
	short := firstRunes(text, quoteLimit)
	out := `"` + Show(strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(short)) + `"`
	if more := utf8.RuneCountInString(text[len(short):]); more > 0 {
		out += fmt.Sprintf(" and %d more characters", more)
	}
	return out
}
