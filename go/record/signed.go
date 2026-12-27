package record

import (
	"bytes"
	"encoding/base64"
	"errors"
	"slices"
	"strings"
)

// Prefix is what a signature covers in front of the canonical JSON. It keeps a message signed for one
// use from being a message of another use. The caller chooses it from what it expects; it is never
// read from the data.
type Prefix string

// The prefixes that a key may sign. The list grows by a change of the contract only.
const (
	PrefixSeal      Prefix = "aviary-seal/v1\n"
	PrefixRunKey    Prefix = "aviary-run-key/v1\n"
	PrefixRunKeyV2  Prefix = "aviary-run-key/v2\n"
	PrefixPolicy    Prefix = "forseti-policy/v1\n"
	PrefixReceipt   Prefix = "vor-receipt/v1\n"
	PrefixKeyChange Prefix = "aviary-key-change/v1\n"
)

// Known is true for a prefix of the closed list.
func (p Prefix) Known() bool {
	switch p {
	case PrefixSeal, PrefixRunKey, PrefixRunKeyV2, PrefixPolicy, PrefixReceipt, PrefixKeyChange:
		return true
	}
	return false
}

// schema is the member "schema" of what is signed under the prefix.
func (p Prefix) schema() string { return strings.TrimSuffix(string(p), "\n") }

// SealPolicy says which signatures a verifier asks for. What a seal says of itself never lowers it.
type SealPolicy string

const (
	// PolicyHybrid asks for both algorithms.
	PolicyHybrid SealPolicy = "hybrid"
	// PolicyPQ asks for ML-DSA-87.
	PolicyPQ SealPolicy = "pq"
)

// Known is true for the two policies.
func (p SealPolicy) Known() bool { return p == PolicyHybrid || p == PolicyPQ }

// met is true when the algorithms with a valid signature are enough. A policy that is not known is
// never met.
func (p SealPolicy) met(valid map[string]bool) bool {
	switch p {
	case PolicyHybrid:
		return valid[AlgMLDSA87] && valid[AlgECDSAP384]
	case PolicyPQ:
		return valid[AlgMLDSA87]
	}
	return false
}

const nameSignatures = "signatures"

var (
	errMalformed = errors.New("record: what was signed is not in the form of the contract")
	errSignature = errors.New("record: a signature does not verify")
	errPolicy    = errors.New("record: the valid signatures are fewer than the policy asks for")
	errPrefix    = errors.New("record: the prefix is not one that a key may sign")
	errSchema    = errors.New("record: the schema is not the one of the prefix")
)

// message gives what a signature covers. The body has no member "signatures".
func message(prefix Prefix, body Value) ([]byte, error) {
	if !prefix.Known() {
		return nil, errPrefix
	}
	if body.kind != Object || body.Get(nameSignatures).kind != Absent {
		return nil, errMalformed
	}
	if !body.Get("schema").is(prefix.schema()) {
		return nil, errSchema
	}
	text, err := body.Canonical()
	if err != nil {
		return nil, err
	}
	return append([]byte(prefix), text...), nil
}

// Sign puts the signature of every signer under the body and gives the canonical bytes of both. The
// body is an object whose schema is the one of the prefix.
func Sign(prefix Prefix, body Value, signers ...Signer) ([]byte, error) {
	covered, err := message(prefix, body)
	if err != nil {
		return nil, err
	}
	if len(signers) == 0 || len(signers) > maxSignatures {
		return nil, errors.New("record: 1 to 16 signers sign")
	}
	var signatures []Value
	for _, signer := range signers {
		signature, err := signer.Sign(covered)
		if err != nil {
			return nil, err
		}
		key := signer.Public()
		// A signer can be a device far away. What it gave is checked before anybody keeps it.
		if !key.verify(covered, signature) {
			return nil, errSignature
		}
		signatures = append(signatures, ObjectValue(
			Field("alg", TextValue(key.alg)), Field("key_id", TextValue(key.id)),
			Field("sig", TextValue(base64.StdEncoding.EncodeToString(signature)))))
	}
	members := append(slices.Clone(body.Members()), Field(nameSignatures, ArrayValue(signatures...)))
	return ObjectValue(members...).Canonical()
}

// maxSignatures is the most entries of "signatures" that are read. Each one costs a pass over the whole
// text, so without a limit a long text with many of them costs the square of its size.
const maxSignatures = 16

// Open checks the signatures of canonical bytes and gives the body, without its signatures. A
// signature of an algorithm or a key that the caller does not have is passed over. One that does not
// verify refuses the whole, also when others do. The keys must come from somewhere the caller trusts:
// with the keys that came along with the data, the answer means only that the data fit together.
func Open(prefix Prefix, signed []byte, policy SealPolicy, keys Keys) (Value, error) {
	return open(prefix, signed, MaxLine, policy, keys, PublicKey.verify, func(Value) error { return nil })
}

// verifier checks one signature over a message. It is PublicKey.verify but for a test that counts.
type verifier func(key PublicKey, message, signature []byte) bool

// open does it for a kind of data with a limit and members of its own. check looks at the body before
// any signature is verified.
func open(prefix Prefix, signed []byte, limit int, policy SealPolicy, keys Keys, verify verifier, check func(Value) error) (Value, error) {
	if !prefix.Known() {
		return Value{}, errPrefix
	}
	value, err := Parse(signed, limit)
	if err != nil {
		return Value{}, err
	}
	if text, err := value.Canonical(); err != nil || !bytes.Equal(text, signed) {
		return Value{}, errMalformed
	}
	list := value.Get(nameSignatures)
	if value.kind != Object || list.kind != Array || len(list.Items()) > maxSignatures {
		return Value{}, errMalformed
	}
	body := ObjectValue(slices.DeleteFunc(slices.Clone(value.Members()), func(m Member) bool {
		return m.Name == nameSignatures
	})...)
	covered, err := message(prefix, body)
	if err != nil {
		return Value{}, err
	}
	if err := check(body); err != nil {
		return Value{}, err
	}
	valid := map[string]bool{}
	for _, entry := range list.Items() {
		alg, id, signature, ok := signatureOf(entry)
		if !ok {
			return Value{}, errMalformed
		}
		key, given := keys.find(alg, id)
		if !given {
			continue
		}
		if !verify(key, covered, signature) {
			return Value{}, errSignature
		}
		valid[alg] = true
	}
	if !policy.met(valid) {
		return Value{}, errPolicy
	}
	return body, nil
}

// signatureOf reads an entry of exactly alg, key_id and sig.
func signatureOf(entry Value) (alg, id string, signature []byte, ok bool) {
	if entry.kind != Object || len(entry.Members()) != 3 {
		return "", "", nil, false
	}
	alg, hasAlg := entry.Get("alg").Text()
	id, hasID := entry.Get("key_id").Text()
	signature, hasSig := base64Of(entry.Get("sig"))
	return alg, id, signature, hasAlg && hasID && hasSig
}

// base64Of gives the bytes of the one base64 text that stands for them. A lenient reader takes
// several texts: with a line feed inside, or with spare bits in the last letter.
func base64Of(value Value) ([]byte, bool) {
	text, ok := value.Text()
	if !ok {
		return nil, false
	}
	data, err := base64.StdEncoding.DecodeString(text)
	if err != nil || base64.StdEncoding.EncodeToString(data) != text {
		return nil, false
	}
	return data, true
}
