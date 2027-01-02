package wire

import (
	"fmt"
	"regexp"
)

const (
	// linePinBytes is a SHA-384, and linePublicBytes X and Y of a key of P-384.
	linePinBytes    = 48
	linePublicBytes = 96
)

var lineChannel = regexp.MustCompile(`^(sign|model|files)$`)

// LineHeadBytes is the length of the first line of every connection to av-line.
const LineHeadBytes = 27

// LineHead is the first line of a connection on which the keeper asks the Mac over this channel. The name of a link of the Mac
// is as long, in great letters.
func LineHead(channel string) string { return fmt.Sprintf("%-*s\n", LineHeadBytes-1, channel) }

// LineConfig is the first message of a keeper to av-line (docs/adr/0025-the-mac-line.md).
type LineConfig struct {
	// Pin is the SHA-384 of the public key of the Mac, in base64.
	Pin string `json:"pin"`
	// Channels is all that the run may ask the Mac for.
	Channels []string `json:"channels"`
}

// Type returns TypeLineConfig.
func (LineConfig) Type() Type { return TypeLineConfig }

// Validate checks the message.
func (m LineConfig) Validate() error {
	if err := checkBase64("pin", m.Pin, linePinBytes, linePinBytes); err != nil {
		return err
	}
	if len(m.Channels) == 0 || len(m.Channels) > 3 {
		return invalid("channels", "not from 1 to 3")
	}
	seen := map[string]bool{}
	for _, c := range m.Channels {
		if !lineChannel.MatchString(c) || seen[c] {
			return invalid("channels", "one is not known, or there twice")
		}
		seen[c] = true
	}
	return nil
}

func (m LineConfig) wireBody() any { return m }

// LineKey is the answer of av-line: the public half of the key that it made for this run.
type LineKey struct {
	// Public is X and Y of a key of P-384, in base64.
	Public string `json:"public"`
}

// Type returns TypeLineKey.
func (LineKey) Type() Type { return TypeLineKey }

// Validate checks the record.
func (m LineKey) Validate() error {
	return checkBase64("public", m.Public, linePublicBytes, linePublicBytes)
}

func (m LineKey) wireBody() any { return m }

// LineState says whether the line to the Mac stands. It is sent with each change.
type LineState struct {
	Up bool `json:"up"`
}

// Type returns TypeLineState.
func (LineState) Type() Type { return TypeLineState }

// Validate checks the record.
func (LineState) Validate() error { return nil }

func (m LineState) wireBody() any { return m }
