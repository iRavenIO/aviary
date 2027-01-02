package wire

import (
	"encoding/base64"
	"testing"
)

func TestTheMessagesOfTheLine(t *testing.T) {
	pin, public := base64.StdEncoding.EncodeToString(make([]byte, 48)), base64.StdEncoding.EncodeToString(make([]byte, 96))
	for name, m := range map[string]Message{
		"no channel":      LineConfig{Pin: pin},
		"a tunnel":        LineConfig{Pin: pin, Channels: []string{"tunnel"}},
		"twice":           LineConfig{Pin: pin, Channels: []string{"sign", "sign"}},
		"a longer pin":    LineConfig{Pin: public, Channels: []string{"sign"}},
		"no pin":          LineConfig{Channels: []string{"sign"}},
		"a compressed":    LineKey{Public: pin},
		"no key":          LineKey{},
		"text in the key": LineKey{Public: "x"},
	} {
		if m.Validate() == nil {
			t.Errorf("%s was taken", name)
		}
	}
}
