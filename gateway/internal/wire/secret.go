package wire

import (
	"errors"
	"fmt"
	"log/slog"
)

// SecretMask is what every printed or logged form of a Secret shows.
const SecretMask = "[secret]"

// Secret holds a credential or the run CA key (ruling G12). Its value never
// appears in fmt output with any verb, in slog output, in json.Marshal
// output or in an error text. The only way to the bytes is Reveal, and the
// only way onto the wire is Encode of a message that holds it.
//
// The zero Secret is empty.
type Secret struct {
	b []byte
}

// NewSecret returns a Secret holding a copy of b.
func NewSecret(b []byte) Secret {
	return Secret{b: append([]byte(nil), b...)}
}

// Reveal returns the bytes. The caller must not log them and should Wipe the
// Secret when it is done.
func (s Secret) Reveal() []byte { return s.b }

// Len returns the number of bytes held.
func (s Secret) Len() int { return len(s.b) }

// Wipe overwrites the bytes with zeros. Copies of the Secret share the same
// bytes, so they are wiped too.
func (s Secret) Wipe() { wipe(s.b) }

// String returns the mask.
func (s Secret) String() string { return SecretMask }

// GoString returns the mask, for %#v.
func (s Secret) GoString() string { return SecretMask }

// Format writes the mask for every verb, so %x, %q and %v show nothing of
// the value either.
func (s Secret) Format(f fmt.State, _ rune) { _, _ = f.Write([]byte(SecretMask)) }

// LogValue makes slog show the mask.
func (s Secret) LogValue() slog.Value { return slog.StringValue(SecretMask) }

// MarshalJSON returns the mask as a JSON string, so a log line that
// marshals a message shows no secret. The wire form is written by Encode.
func (s Secret) MarshalJSON() ([]byte, error) { return []byte(`"` + SecretMask + `"`), nil }

// MarshalText returns the mask.
func (s Secret) MarshalText() ([]byte, error) { return []byte(SecretMask), nil }

var errSecretUnmarshal = errors.New("wire: a Secret is decoded only by Decode")

// UnmarshalJSON refuses: a Secret is filled only by the message decoders,
// so a masked log line can never be read back as a value.
func (s *Secret) UnmarshalJSON([]byte) error { return errSecretUnmarshal }

// UnmarshalText refuses, as UnmarshalJSON does.
func (s *Secret) UnmarshalText([]byte) error { return errSecretUnmarshal }
