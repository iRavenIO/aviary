// Package verify checks the detached OpenPGP signature of a release's SHA256SUMS (spec 8.3
// step 1, plan ruling Q4, ADR 0008).
//
// The only trusted key is the one carried in the app (package keys). No key server is asked
// at run time. A valid signature from any other key is refused.
package verify

import (
	"bytes"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"

	"github.com/ProtonMail/go-crypto/openpgp"

	"gitlab.com/koushamad/aviary/imagebuilder/keys"
)

// MaxSignatureBytes is the largest armoured signature checked. A detached signature is under
// a kilobyte. Spec is silent on the limit.
const MaxSignatureBytes = 64 << 10

// Errors returned by this package.
var (
	ErrKey       = errors.New("the trusted key is not usable")
	ErrSignature = errors.New("the signature does not verify against the trusted key")
	ErrOtherKey  = errors.New("the signature was made by a key that is not trusted")
)

// Verifier checks detached signatures against exactly one public key.
// It implements fetch.SignatureVerifier.
type Verifier struct {
	keyring     openpgp.EntityList
	fingerprint []byte
}

// Bundled returns the verifier for the Ubuntu cloud image signing key carried in the app.
func Bundled() (*Verifier, error) {
	return New(keys.UbuntuCloudImages, keys.UbuntuCloudImagesFingerprint)
}

// New reads one armoured public key and checks that its primary key has the fingerprint
// given in hex. Spaces in the fingerprint are ignored and case does not matter.
func New(armoredKey []byte, fingerprint string) (*Verifier, error) {
	want, err := hex.DecodeString(strings.ReplaceAll(fingerprint, " ", ""))
	if err != nil || len(want) == 0 {
		return nil, fmt.Errorf("%w: fingerprint %q is not hex", ErrKey, fingerprint)
	}
	ring, err := openpgp.ReadArmoredKeyRing(bytes.NewReader(armoredKey))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrKey, err)
	}
	if len(ring) != 1 {
		return nil, fmt.Errorf("%w: the key file holds %d keys, not exactly one", ErrKey, len(ring))
	}
	e := ring[0]
	if e.PrivateKey != nil {
		return nil, fmt.Errorf("%w: the key file holds a private key", ErrKey)
	}
	if !bytes.Equal(e.PrimaryKey.Fingerprint, want) {
		return nil, fmt.Errorf("%w: the key has fingerprint %X, not %X", ErrKey, e.PrimaryKey.Fingerprint, want)
	}
	return &Verifier{keyring: ring, fingerprint: want}, nil
}

// Fingerprint is the trusted key's fingerprint in upper-case hex.
func (v *Verifier) Fingerprint() string {
	return strings.ToUpper(hex.EncodeToString(v.fingerprint))
}

// VerifyDetached returns nil only when signature is an armoured detached signature of signed,
// made by the trusted key, and valid now.
func (v *Verifier) VerifyDetached(signed, signature []byte) error {
	if len(signature) > MaxSignatureBytes {
		return fmt.Errorf("%w: the signature is larger than %d bytes", ErrSignature, MaxSignatureBytes)
	}
	signer, err := openpgp.CheckArmoredDetachedSignature(v.keyring, bytes.NewReader(signed), bytes.NewReader(signature), nil)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrSignature, err)
	}
	// The keyring holds one key, so any other signer is a fault. The check stays so that the
	// rule does not rest on the keyring alone.
	if signer == nil || signer.PrimaryKey == nil || !bytes.Equal(signer.PrimaryKey.Fingerprint, v.fingerprint) {
		return ErrOtherKey
	}
	return nil
}
