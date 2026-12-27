package record

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/mldsa"
	"crypto/rand"
	"crypto/sha512"
	"errors"
	"fmt"
	"slices"
)

// The algorithms of a signature.
const (
	AlgMLDSA87   = "ml-dsa-87"
	AlgECDSAP384 = "ecdsa-p384-sha384"
)

// uncompressed is the byte in front of X and Y that the standard library wants and a key of the log
// does not have.
const uncompressed = 0x04

// PublicKey is a key that checks signatures. The zero PublicKey checks none.
type PublicKey struct {
	alg, id string
	raw     []byte
	ec      *ecdsa.PublicKey
}

// NewPublicKey reads the raw form of section 8 of the contract: 2,592 bytes of ML-DSA-87, or X and Y
// of P-384 in 96 bytes.
func NewPublicKey(alg string, raw []byte) (PublicKey, error) {
	key := PublicKey{alg: alg, id: hashName + DigestOf(raw).SHA384, raw: slices.Clone(raw)}
	var err error
	switch alg {
	case AlgMLDSA87:
		// The parsed form is some twenty times as large, and a file can bring many keys along.
		_, err = mldsa.NewPublicKey(mldsa.MLDSA87(), raw)
	case AlgECDSAP384:
		point := append([]byte{uncompressed}, raw...)
		key.ec, err = ecdsa.ParseUncompressedPublicKey(elliptic.P384(), point)
	default:
		err = errors.New("the algorithm is not known")
	}
	if err != nil {
		return PublicKey{}, fmt.Errorf("record: a public key: %w", err)
	}
	return key, nil
}

// Algorithm is the name of the algorithm.
func (k PublicKey) Algorithm() string { return k.alg }

// ID is the name of the key: "sha384:" and the plain SHA-384 of the raw key.
func (k PublicKey) ID() string { return k.id }

// Raw gives the raw form.
func (k PublicKey) Raw() []byte { return slices.Clone(k.raw) }

// verify is true for a valid signature over the message.
func (k PublicKey) verify(message, signature []byte) bool {
	switch {
	case k.alg == AlgMLDSA87:
		key, err := mldsa.NewPublicKey(mldsa.MLDSA87(), k.raw)
		return err == nil && mldsa.Verify(key, message, signature, nil) == nil
	case k.alg == AlgECDSAP384 && k.ec != nil:
		digest := sha512.Sum384(message)
		// VerifyASN1 takes the strict DER form alone.
		return ecdsa.VerifyASN1(k.ec, digest[:], signature)
	}
	return false
}

// Keys are the keys a verifier was given, by their id.
type Keys map[string]PublicKey

// KeysOf makes a set of keys.
func KeysOf(keys ...PublicKey) Keys {
	out := make(Keys, len(keys))
	for _, key := range keys {
		out[key.id] = key
	}
	return out
}

// find gives the key of an algorithm.
func (k Keys) find(alg, id string) (PublicKey, bool) {
	key, ok := k[id]
	return key, ok && key.alg == alg && key.id == id
}

// Signer makes signatures with one key, wherever that key is kept.
type Signer interface {
	Public() PublicKey
	// Sign signs the message itself, not a digest of it.
	Sign(message []byte) ([]byte, error)
}

// memorySigner keeps a private key in memory.
type memorySigner struct {
	public PublicKey
	sign   func(message []byte) ([]byte, error)
}

func (s memorySigner) Public() PublicKey                   { return s.public }
func (s memorySigner) Sign(message []byte) ([]byte, error) { return s.sign(message) }

// NewSigner reads a private key as section 8 of the contract keeps it: the seed of ML-DSA-87, 32
// bytes, or the number of P-384, 48 bytes. The key stays in the memory of the program.
func NewSigner(alg string, private []byte) (Signer, error) {
	switch alg {
	case AlgMLDSA87:
		key, err := mldsa.NewPrivateKey(mldsa.MLDSA87(), private)
		if err != nil {
			return nil, errors.New("record: a private key of ML-DSA-87 is a seed of 32 bytes")
		}
		public, err := NewPublicKey(alg, key.PublicKey().Bytes())
		return memorySigner{public, func(message []byte) ([]byte, error) {
			return key.Sign(rand.Reader, message, crypto.Hash(0))
		}}, err
	case AlgECDSAP384:
		key, err := ecdsa.ParseRawPrivateKey(elliptic.P384(), private)
		if err != nil {
			return nil, errors.New("record: a private key of P-384 is a number of 48 bytes")
		}
		point, err := key.PublicKey.Bytes()
		if err != nil {
			return nil, errors.New("record: the private key has no public key")
		}
		public, err := NewPublicKey(alg, point[1:])
		return memorySigner{public, func(message []byte) ([]byte, error) {
			digest := sha512.Sum384(message)
			return ecdsa.SignASN1(rand.Reader, key, digest[:])
		}}, err
	}
	return nil, errors.New("record: the algorithm of a private key is not known")
}
