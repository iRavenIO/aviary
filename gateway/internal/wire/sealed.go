package wire

import "encoding/base64"

// Sizes of the sealed form of a secret: HPKE with the KEM MLKEM1024P384 and a tag of 16 bytes.
const (
	// SealingKeyBytes is the length of the public key, and of the encapsulated key of one value.
	SealingKeyBytes = 1665
	// MaxSealedBytes is the largest ciphertext of one value, with its tag.
	MaxSealedBytes = 1 << 16
	// MaxSealedForBytes is the longest text of SealedSecret.For.
	MaxSealedForBytes = 1 << 14

	sealTagBytes = 16
)

// MakeSealingKey asks av-injector for the key that secrets of the run are sealed to. It comes before injector-config, at
// most once, and only from the keeper of a cluster.
type MakeSealingKey struct{}

// Type returns TypeMakeSealingKey.
func (MakeSealingKey) Type() Type { return TypeMakeSealingKey }

// Validate checks the message.
func (MakeSealingKey) Validate() error { return nil }

func (m MakeSealingKey) wireBody() any { return m }

// SealedSecret hands av-injector a value that only it can open.
type SealedSecret struct {
	// For is the secret as the request of the run has it, in canonical JSON. The value is bound to it and to the run.
	For string `json:"for"`
	// Enc is the encapsulated key and Ciphertext the sealed value with its tag, both in base64.
	Enc        string `json:"enc"`
	Ciphertext string `json:"ciphertext"`
}

// Type returns TypeSealedSecret.
func (SealedSecret) Type() Type { return TypeSealedSecret }

// Validate checks the message.
func (m SealedSecret) Validate() error {
	if len(m.For) == 0 || len(m.For) > MaxSealedForBytes {
		return invalid("for", "not from 1 to %d bytes", MaxSealedForBytes)
	}
	if err := checkBase64("enc", m.Enc, SealingKeyBytes, SealingKeyBytes); err != nil {
		return err
	}
	return checkBase64("ciphertext", m.Ciphertext, sealTagBytes+1, MaxSealedBytes)
}

func (m SealedSecret) wireBody() any { return m }

// SealingKey is the public half of the key that av-injector made.
type SealingKey struct {
	// Public is the key in base64.
	Public string `json:"public"`
}

// Type returns TypeSealingKey.
func (SealingKey) Type() Type { return TypeSealingKey }

// Validate checks the record.
func (m SealingKey) Validate() error {
	return checkBase64("public", m.Public, SealingKeyBytes, SealingKeyBytes)
}

func (m SealingKey) wireBody() any { return m }

// SecretOpened answers a SealedSecret. It does not say why a value did not open.
type SecretOpened struct {
	Slot   string `json:"slot"`
	Opened bool   `json:"opened"`
}

// Type returns TypeSecretOpened.
func (SecretOpened) Type() Type { return TypeSecretOpened }

// Validate checks the record.
func (m SecretOpened) Validate() error { return checkIdentifier("slot", m.Slot, true) }

func (m SecretOpened) wireBody() any { return m }

// checkBase64 takes the one usual form of from to most bytes.
func checkBase64(field, s string, from, most int) error {
	if len(s) > base64.StdEncoding.EncodedLen(most) {
		return invalid(field, "longer than %d bytes", most)
	}
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || base64.StdEncoding.EncodeToString(b) != s {
		return invalid(field, "not base64")
	}
	if len(b) < from || len(b) > most {
		return invalid(field, "not from %d to %d bytes", from, most)
	}
	return nil
}
