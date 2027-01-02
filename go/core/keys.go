package core

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha512"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/iRavenIO/aviary/go/core/crypt"
	"github.com/iRavenIO/aviary/go/record"
)

// SealKeys has the private halves of the core's keys, wherever they are. A key service takes the place of
// [FileKeys] here.
type SealKeys interface {
	// Signers gives the key of ML-DSA-87 and then the one of P-384. It is asked once, at the start.
	Signers() ([]record.Signer, error)
}

// StoreKey has the installation's key, which wraps the key of every run.
type StoreKey interface {
	// StoreKey gives 32 bytes.
	StoreKey() ([]byte, error)
}

// The files of the keys. A Secret with these three names, mounted as a folder, is such a folder.
const (
	fileMLDSA = "ml-dsa-87"
	fileECDSA = "ecdsa-p384"
	fileStore = "store-key"
)

// FileKeys reads the keys from a folder: the seed of ML-DSA-87 (32 bytes), the number of P-384 (48 bytes), and
// the key of the store (32 bytes). It must not be on the volume of the core.
type FileKeys string

// Signers is part of [SealKeys].
func (f FileKeys) Signers() ([]record.Signer, error) {
	var out []record.Signer
	for _, key := range []struct{ file, alg string }{{fileMLDSA, record.AlgMLDSA87}, {fileECDSA, record.AlgECDSAP384}} {
		raw, err := f.read(key.file)
		if err != nil {
			return nil, err
		}
		signer, err := record.NewSigner(key.alg, raw)
		clear(raw)
		if err != nil {
			return nil, err
		}
		out = append(out, signer)
	}
	return out, nil
}

// StoreKey is part of [StoreKey].
func (f FileKeys) StoreKey() ([]byte, error) { return f.read(fileStore) }

// mostKey is more than any of the three keys has.
const mostKey = 1024

// read gives the content of a key file that only its owner and its group can read. A Secret is mounted with
// links, so the look is at the file behind them.
func (f FileKeys) read(name string) ([]byte, error) {
	path := filepath.Join(string(f), name)
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("core: the key file %s is missing: %w", path, os.ErrNotExist)
	} else if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()
	info, err := file.Stat()
	switch {
	case err != nil:
		return nil, err
	case !info.Mode().IsRegular():
		return nil, fmt.Errorf("core: the key %s is no file", path)
	case info.Mode().Perm()&0o037 != 0:
		return nil, fmt.Errorf("core: the key file %s can be read or changed by others (mode %04o): the mode is 0440 or less", path, info.Mode().Perm())
	}
	raw, err := io.ReadAll(io.LimitReader(file, mostKey+1))
	if err == nil && len(raw) > mostKey {
		err = fmt.Errorf("core: the key file %s is too long to be a key", path)
	}
	return raw, err
}

// MakeFileKeys makes the three keys in a folder. It never writes over one that is there: with a new key of the
// store nothing in it opens any more, and new seal keys are a new pin for every client.
func MakeFileKeys(folder string) (FileKeys, error) {
	seed := make([]byte, 32)
	_, _ = rand.Read(seed)
	private, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return "", err
	}
	number, err := private.Bytes()
	if err != nil {
		return "", err
	}
	for name, key := range map[string][]byte{fileMLDSA: seed, fileECDSA: number, fileStore: crypt.NewKey()} {
		if err := writeNew(filepath.Join(folder, name), key); err != nil {
			return "", err
		}
	}
	return FileKeys(folder), syncFolder(folder)
}

// signersOf takes the keys and holds them against the contract: the core signs with both or not at all.
func signersOf(keys SealKeys) ([]record.Signer, error) {
	if keys == nil {
		return nil, errors.New("core: there are no seal keys")
	}
	signers, err := keys.Signers()
	if err != nil {
		return nil, fmt.Errorf("core: the seal keys: %w", err)
	}
	if len(signers) != 2 || signers[0].Public().Algorithm() != record.AlgMLDSA87 || signers[1].Public().Algorithm() != record.AlgECDSAP384 {
		return nil, errors.New("core: the seal keys are one of ML-DSA-87 and then one of P-384")
	}
	return signers, nil
}

// storeKeys are the keys that come from the one of the store.
type storeKeys struct {
	wrap crypt.Key
	// mark is for the MAC of the mark outside the volume.
	mark []byte
	// starts is for the MAC under which the number of a start is kept.
	starts []byte
}

const (
	markKeyText   = "aviary-core-mark/v1 mac"
	startsKeyText = "aviary-core-starts/v1 mac"
)

func storeKeysOf(key StoreKey) (out storeKeys, err error) {
	if key == nil {
		return out, errors.New("core: there is no key of the store")
	}
	raw, err := key.StoreKey()
	if err != nil {
		return out, fmt.Errorf("core: the key of the store: %w", err)
	}
	defer clear(raw)
	if out.wrap, err = crypt.OpenKey(raw); err != nil {
		return out, err
	}
	if out.mark, err = hkdf.Key(sha512.New384, raw, nil, markKeyText, sha512.Size384); err != nil {
		return out, err
	}
	out.starts, err = hkdf.Key(sha512.New384, raw, nil, startsKeyText, sha512.Size384)
	return out, err
}
