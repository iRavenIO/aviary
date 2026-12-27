// Package testkeys gives the tests of this module seal keys made by chance.
package testkeys

import (
	"crypto/rand"

	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
)

// Sender is a sender id for tests.
const Sender = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"

// New gives the two signers of a core and what it shows of itself.
func New() ([]record.Signer, runkey.Identity) {
	seed, number := make([]byte, 32), make([]byte, 48)
	_, _ = rand.Read(seed)
	_, _ = rand.Read(number[1:])
	first, err := record.NewSigner(record.AlgMLDSA87, seed)
	if err != nil {
		panic(err)
	}
	second, err := record.NewSigner(record.AlgECDSAP384, number)
	if err != nil {
		panic(err)
	}
	return []record.Signer{first, second}, runkey.Identity{Sender: Sender, Keys: []record.PublicKey{first.Public(), second.Public()}}
}
