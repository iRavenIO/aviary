package record

import (
	"crypto/sha256"
	"crypto/sha512"
	"encoding/hex"
	"strings"
)

const hashName = "sha384:"

// Hash is the hash of a record or of an installation body. The zero Hash means "none": the first
// record of a run names none.
type Hash [sha512.Size384]byte

// HashOf gives SHA-384 of a zero byte and then the bytes. The zero byte is the leaf form of RFC
// 9162. A digest of content, such as a blob, has no zero byte: see [DigestOf].
func HashOf(data []byte) Hash {
	h := sha512.New384()
	h.Write([]byte{0})
	h.Write(data)
	var out Hash
	h.Sum(out[:0])
	return out
}

// ParseHash reads "sha384:" and 96 lower-case hex digits, and no other form.
func ParseHash(text string) (Hash, bool) {
	digits, named := strings.CutPrefix(text, hashName)
	var out Hash
	if !named || !hexDigits(digits, 2*len(out)) {
		return Hash{}, false
	}
	if _, err := hex.Decode(out[:], []byte(digits)); err != nil {
		return Hash{}, false
	}
	return out, true
}

// IsZero is true for "none".
func (h Hash) IsZero() bool { return h == Hash{} }

func (h Hash) String() string { return hashName + hex.EncodeToString(h[:]) }

// Digest names content by both of its digests, in hex and without the name of the algorithm, as the
// members of a record hold it.
type Digest struct{ SHA256, SHA384 string }

// DigestOf gives the digests of the content.
func DigestOf(content []byte) Digest {
	short, long := sha256.Sum256(content), sha512.Sum384(content)
	return Digest{SHA256: hex.EncodeToString(short[:]), SHA384: hex.EncodeToString(long[:])}
}

func (d Digest) value() Value {
	return ObjectValue(Field("sha256", TextValue(d.SHA256)), Field("sha384", TextValue(d.SHA384)))
}

// hexDigits is true for exactly count lower-case hex digits.
func hexDigits(text string, count int) bool {
	if len(text) != count {
		return false
	}
	for i := range len(text) {
		if c := text[i]; !digit(c) && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}
