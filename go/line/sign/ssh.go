package sign

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rsa"
	"crypto/sha256"
	_ "crypto/sha512" // for crypto.SHA384 and crypto.SHA512
	"encoding/base64"
	"encoding/binary"
	"math/big"
	"slices"
	"strings"
	"unicode/utf8"
)

// The messages of an SSH agent that are used here (draft-miller-ssh-agent).
const (
	failure           = 5
	requestIdentities = 11
	identitiesAnswer  = 12
	signRequest       = 13
	signResponse      = 14

	rsaSHA256 = 2
	rsaSHA512 = 4
)

// reader takes an SSH message apart. After the first thing that is not there it gives nothing more.
type reader struct {
	rest []byte
	bad  bool
}

func (r *reader) take(n int) []byte {
	if r.bad || n < 0 || n > len(r.rest) {
		r.bad = true
		return nil
	}
	out := r.rest[:n:n]
	r.rest = r.rest[n:]
	return out
}

func (r *reader) octet() byte {
	if b := r.take(1); b != nil {
		return b[0]
	}
	return 0
}

func (r *reader) number() uint32 {
	if b := r.take(4); b != nil {
		return binary.BigEndian.Uint32(b)
	}
	return 0
}

func (r *reader) bytes() []byte {
	n := r.number()
	if int64(n) > int64(len(r.rest)) {
		r.bad = true
	}
	return r.take(int(n))
}

func (r *reader) text() string { return string(r.bytes()) }

// done says whether all was there and nothing is left.
func (r *reader) done() bool { return !r.bad && len(r.rest) == 0 }

func put(to []byte, parts ...[]byte) []byte {
	for _, p := range parts {
		to = binary.BigEndian.AppendUint32(to, uint32(len(p)))
		to = append(to, p...)
	}
	return to
}

// List is the question for the keys.
func List() []byte { return []byte{requestIdentities} }

// IsList says whether the message is the question for the keys.
func IsList(message []byte) bool { return bytes.Equal(message, List()) }

// Listed is the answer to List with this one key, or with none.
func Listed(key []byte, comment string) []byte {
	if key == nil {
		return []byte{identitiesAnswer, 0, 0, 0, 0}
	}
	return put([]byte{identitiesAnswer, 0, 0, 0, 1}, key, []byte(comment))
}

// Keys reads the answer to List.
func Keys(reply []byte) (keys [][]byte, good bool) {
	r := reader{rest: reply}
	if r.octet() != identitiesAnswer {
		return nil, false
	}
	for n := r.number(); n > 0 && !r.bad; n-- {
		keys = append(keys, r.bytes())
		_ = r.bytes()
	}
	return keys, r.done()
}

// Answers says whether the reply is one of an agent to this message, and not a failure.
func Answers(message, reply []byte) bool {
	if len(message) == 0 || len(reply) == 0 {
		return false
	}
	switch message[0] {
	case requestIdentities:
		_, good := Keys(reply)
		return good
	case signRequest:
		r := reader{rest: reply}
		return r.octet() == signResponse && len(r.bytes()) > 0 && r.done()
	}
	return false
}

// Failure is what an agent says when it does not do it.
func Failure() []byte { return []byte{failure} }

// A Wish is a request for a signature, taken apart. Exactly one of SignIn and Git says what it is for.
type Wish struct {
	Key    []byte
	SignIn *SignIn
	Git    bool // a commit or a tag: a signature of Git over the sum of a text
}

// SignIn is a connection of SSH at the point where the person's key is needed.
type SignIn struct {
	User string
	// Session is the sum that both ends of the connection made, and the server signed.
	Session []byte
	// HostKey is there when the program bound its request to the server.
	HostKey []byte
}

const mostUser = 64

// Parse reads a request for a signature. It gives nothing for a message whose use it does not know: an unknown text could be
// the sign-in to another place.
func Parse(message []byte) *Wish {
	r := reader{rest: message}
	if r.octet() != signRequest {
		return nil
	}
	key, data, flags := r.bytes(), r.bytes(), r.number()
	kind := kindOf(key)
	if !r.done() || kind == "" {
		return nil
	}
	algorithm := kind
	if kind == "ssh-rsa" {
		switch flags {
		case rsaSHA256:
			algorithm = "rsa-sha2-256"
		case rsaSHA512:
			algorithm = "rsa-sha2-512"
		default:
			return nil
		}
	} else if flags != 0 {
		return nil
	}
	w := &Wish{Key: key}
	if rest, is := bytes.CutPrefix(data, []byte("SSHSIG")); is {
		r := reader{rest: rest}
		space, reserved, sum, over := r.text(), r.bytes(), r.text(), r.bytes()
		if !r.done() || space != "git" || len(reserved) != 0 || (sum != "sha256" || len(over) != 32) && (sum != "sha512" || len(over) != 64) {
			return nil
		}
		w.Git = true
		return w
	}
	d := reader{rest: data}
	s := &SignIn{Session: d.bytes()}
	again := d.octet()
	s.User = d.text()
	service, method, signed, as, same := d.text(), d.text(), d.octet(), d.text(), d.bytes()
	if method == "publickey-hostbound-v00@openssh.com" {
		if s.HostKey = d.bytes(); len(s.HostKey) == 0 {
			return nil
		}
	} else if method != "publickey" {
		return nil
	}
	if !d.done() || again != 50 || service != "ssh-connection" || signed != 1 || as != algorithm || !bytes.Equal(same, key) ||
		len(s.Session) < 20 || len(s.Session) > 64 || !plain(s.User, mostUser) {
		return nil
	}
	w.SignIn = s
	return w
}

// plain says whether a name can be shown as it is: words of ASCII without a space.
func plain(s string, most int) bool {
	return s != "" && len(s) <= most && utf8.ValidString(s) && !strings.ContainsFunc(s, func(c rune) bool { return c <= ' ' || c > '~' })
}

// Fingerprint is the name of a key as ssh-keygen writes it.
func Fingerprint(key []byte) string {
	sum := sha256.Sum256(key)
	return "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
}

var kinds = []string{"ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa",
	"sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com"}

func kindOf(key []byte) string {
	r := reader{rest: key}
	if kind := r.text(); slices.Contains(kinds, kind) && len(r.rest) > 0 {
		return kind
	}
	return ""
}

// proved says whether the owner of the host key signed this sum.
func proved(key, signature, sum []byte) bool {
	k, s := reader{rest: key}, reader{rest: signature}
	kind, algorithm, value := k.text(), s.text(), s.bytes()
	if !s.done() {
		return false
	}
	if kind != "ssh-rsa" && kind != algorithm {
		return false
	}
	switch kind {
	case "ssh-ed25519":
		public := k.bytes()
		return k.done() && len(public) == ed25519.PublicKeySize && ed25519.Verify(public, sum, value)
	case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
		curve, over := elliptic.P256(), crypto.SHA256
		switch kind {
		case "ecdsa-sha2-nistp384":
			curve, over = elliptic.P384(), crypto.SHA384
		case "ecdsa-sha2-nistp521":
			curve, over = elliptic.P521(), crypto.SHA512
		}
		name, point := k.text(), k.bytes()
		if !k.done() || name != strings.TrimPrefix(kind, "ecdsa-sha2-") {
			return false
		}
		public, err := ecdsa.ParseUncompressedPublicKey(curve, point)
		v := reader{rest: value}
		a, b := v.bytes(), v.bytes()
		if err != nil || !v.done() || !positive(a) || !positive(b) {
			return false
		}
		h := over.New()
		h.Write(sum)
		return ecdsa.Verify(public, h.Sum(nil), new(big.Int).SetBytes(a), new(big.Int).SetBytes(b))
	case "ssh-rsa":
		e, n := k.bytes(), k.bytes()
		if !k.done() || !positive(e) || !positive(n) || len(e) > 4 {
			return false
		}
		public := &rsa.PublicKey{N: new(big.Int).SetBytes(n), E: int(new(big.Int).SetBytes(e).Int64())}
		if public.N.BitLen() < 2048 || public.N.BitLen() > 16384 {
			return false
		}
		over := crypto.SHA256
		switch algorithm {
		case "rsa-sha2-256":
		case "rsa-sha2-512":
			over = crypto.SHA512
		default:
			return false
		}
		h := over.New()
		h.Write(sum)
		return rsa.VerifyPKCS1v15(public, over, h.Sum(nil), value) == nil
	}
	return false
}

func positive(b []byte) bool { return len(b) > 0 && len(b) <= 2049 && b[0]&0x80 == 0 }
