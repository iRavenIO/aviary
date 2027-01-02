package sign

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha512"
	"encoding/binary"
	"math/big"
	"strings"
	"testing"
)

func s(parts ...string) []byte {
	var out []byte
	for _, p := range parts {
		out = put(out, []byte(p))
	}
	return out
}

func wish(key, data []byte, flags uint32) []byte {
	return binary.BigEndian.AppendUint32(put([]byte{signRequest}, key, data), flags)
}

func signIn(session, user, service, method string, signed byte, algorithm string, key []byte, more ...string) []byte {
	out := append(s(session), 50)
	out = append(append(out, s(user, service, method)...), signed)
	return append(put(append(out, s(algorithm)...), key), s(more...)...)
}

// owner makes the key of a server and signs with it.
func owner(t *testing.T) (key []byte, sign func(sum []byte) []byte) {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return s("ssh-ed25519", string(public)), func(sum []byte) []byte { return s("ssh-ed25519", string(ed25519.Sign(private, sum))) }
}

func TestAWishSaysWhatItIsFor(t *testing.T) {
	key, _ := owner(t)
	session := strings.Repeat("h", 32)
	const service, method = "ssh-connection", "publickey"
	good := signIn(session, "git", service, method, 1, "ssh-ed25519", key)
	commit := append([]byte("SSHSIG"), s("git", "", "sha512", strings.Repeat("x", 64))...)
	rsaKey := s("ssh-rsa", "\x01\x00\x01", "\x00\xff")

	if w := Parse(wish(key, good, 0)); w == nil || w.Git || w.SignIn == nil || w.SignIn.User != "git" || string(w.SignIn.Session) != session || !bytes.Equal(w.Key, key) {
		t.Errorf("a sign-in is %+v", w)
	}
	if w := Parse(wish(key, commit, 0)); w == nil || !w.Git || w.SignIn != nil {
		t.Errorf("a commit is %+v", w)
	}
	bound := signIn(session, "git", service, "publickey-hostbound-v00@openssh.com", 1, "ssh-ed25519", key, "host key")
	if w := Parse(wish(key, bound, 0)); w == nil || string(w.SignIn.HostKey) != "host key" {
		t.Errorf("a bound sign-in is %+v", w)
	}
	if Parse(wish(rsaKey, signIn(session, "git", service, method, 1, "rsa-sha2-512", rsaKey), rsaSHA512)) == nil {
		t.Error("a sign-in with RSA was refused")
	}

	for name, message := range map[string][]byte{
		"nothing":                 {},
		"another message":         {17, 0},
		"cut off":                 wish(key, good, 0)[:60],
		"with a rest":             append(wish(key, good, 0), 1),
		"a text that says naught": wish(key, []byte("please"), 0),
		"another space of names":  wish(key, append([]byte("SSHSIG"), s("file", "", "sha512", strings.Repeat("x", 64))...), 0),
		"a sum of another length": wish(key, append([]byte("SSHSIG"), s("git", "", "sha512", "x")...), 0),
		"another use":             wish(key, append([]byte("SSHSIG"), s("git", "x", "sha512", strings.Repeat("x", 64))...), 0),
		"a commit with a rest":    wish(key, append(bytes.Clone(commit), 0), 0),
		"another service":         wish(key, signIn(session, "git", "ssh-userauth", method, 1, "ssh-ed25519", key), 0),
		"another method":          wish(key, signIn(session, "git", service, "hostbased", 1, "ssh-ed25519", key), 0),
		"not signed":              wish(key, signIn(session, "git", service, method, 0, "ssh-ed25519", key), 0),
		"another key inside":      wish(key, signIn(session, "git", service, method, 1, "ssh-ed25519", rsaKey), 0),
		"a sign-in with a rest":   wish(key, append(bytes.Clone(good), 0), 0),
		"a short sum":             wish(key, signIn("short", "git", service, method, 1, "ssh-ed25519", key), 0),
		"a name on two lines":     wish(key, signIn(session, "git\nroot", service, method, 1, "ssh-ed25519", key), 0),
		"no host key":             wish(key, signIn(session, "git", service, "publickey-hostbound-v00@openssh.com", 1, "ssh-ed25519", key, ""), 0),
		"flags of another kind":   wish(key, good, rsaSHA256),
		"RSA with SHA-1":          wish(rsaKey, signIn(session, "git", service, method, 1, "ssh-rsa", rsaKey), 0),
		"no key":                  wish(s("x"), good, 0),
	} {
		if w := Parse(message); w != nil {
			t.Errorf("%s: it is taken as %+v", name, w)
		}
	}
}

func TestAServerProvesOnlyItsOwnConnection(t *testing.T) {
	sum := bytes.Repeat([]byte{7}, 32)
	in := &SignIn{User: "git", Session: sum}
	key, sign := owner(t)
	other, _ := owner(t)

	curve, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	point, _ := curve.PublicKey.Bytes()
	long := sha512.Sum384(sum)
	a, b, _ := ecdsa.Sign(rand.Reader, curve, long[:])
	number := func(n *big.Int) string { return string(append([]byte{0}, n.Bytes()...)) }

	big2, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	longer := sha512.Sum512(sum)
	byRSA, _ := rsa.SignPKCS1v15(rand.Reader, big2, crypto.SHA512, longer[:])
	rsaKey := s("ssh-rsa", "\x01\x00\x01", number(big2.N))

	for name, one := range map[string]struct {
		server *Server
		in     *SignIn
		good   bool
	}{
		"its own":                {&Server{"a.example", key, sign(sum)}, in, true},
		"bound to it":            {&Server{"a.example", key, sign(sum)}, &SignIn{Session: sum, HostKey: key}, true},
		"with ECDSA":             {&Server{"a.example", s("ecdsa-sha2-nistp384", "nistp384", string(point)), s("ecdsa-sha2-nistp384", string(s(number(a), number(b))))}, in, true},
		"with RSA":               {&Server{"a.example", rsaKey, s("rsa-sha2-512", string(byRSA))}, in, true},
		"with RSA, another sum":  {&Server{"a.example", rsaKey, s("rsa-sha2-256", string(byRSA))}, in, false},
		"with RSA, the old way":  {&Server{"a.example", rsaKey, s("ssh-rsa", string(byRSA))}, in, false},
		"bound to another":       {&Server{"a.example", key, sign(sum)}, &SignIn{Session: sum, HostKey: other}, false},
		"another connection":     {&Server{"a.example", key, sign([]byte("another connection, of 32 bytes."))}, in, false},
		"another key":            {&Server{"a.example", other, sign(sum)}, in, false},
		"another curve in there": {&Server{"a.example", s("ecdsa-sha2-nistp384", "nistp256", string(point)), s("ecdsa-sha2-nistp384", string(s(number(a), number(b))))}, in, false},
		"no server":              {nil, in, false},
		"no connection":          {&Server{"a.example", key, sign(sum)}, nil, false},
	} {
		if one.server.Proves(one.in) != one.good {
			t.Errorf("%s: it is not %v", name, one.good)
		}
	}
}

func TestQuestionsAndAnswers(t *testing.T) {
	key, sign := owner(t)
	ask := Ask{Message: List(), Server: &Server{Name: "git.example.com", HostKey: key, Signature: sign(nil)}}
	var b bytes.Buffer
	if err := WriteAsk(&b, ask); err != nil {
		t.Fatal(err)
	}
	if got, err := ReadAsk(&b); err != nil || got.Server.Name != ask.Server.Name || !IsList(got.Message) {
		t.Errorf("%+v, %v", got, err)
	}
	for name, text := range map[string]string{
		"nothing":             ``,
		"no message":          `{}`,
		"something more":      `{"message":"Cw==","host":"a"}`,
		"two":                 `{"message":"Cw=="}{}`,
		"a name with a space": `{"message":"Cw==","server":{"name":"github.com and more","host_key":"AA==","signature":"AA=="}}`,
		"a name on two lines": `{"message":"Cw==","server":{"name":"github.com\n","host_key":"AA==","signature":"AA=="}}`,
		"another alphabet":    `{"message":"Cw==","server":{"name":"gіthub.com","host_key":"AA==","signature":"AA=="}}`,
		"too long":            `{"message":"` + strings.Repeat("A", mostFrame) + `"}`,
	} {
		if got, err := ReadAsk(strings.NewReader(text)); err == nil {
			t.Errorf("%s: it was taken: %+v", name, got)
		}
	}
	for name, a := range map[string]Answer{
		"both": {Message: []byte{1}, Refused: Denied}, "neither": {}, "another reason": {Refused: "because"}, "another scope": {Message: []byte{1}, Scope: "always"},
	} {
		if WriteAnswer(&b, a) == nil {
			t.Errorf("%s: it was sent", name)
		}
	}
}

func TestTheAnswerOfAnAgentFitsTheQuestion(t *testing.T) {
	key, _ := owner(t)
	wanted, signed := wish(key, []byte("x"), 0), put([]byte{signResponse}, []byte("signature"))
	for name, one := range map[string]struct {
		message, reply []byte
		good           bool
	}{
		"a list":           {List(), Listed(key, "one"), true},
		"no keys":          {List(), Listed(nil, ""), true},
		"a list cut off":   {List(), Listed(key, "one")[:20], false},
		"a signature":      {wanted, signed, true},
		"more than one":    {wanted, append(bytes.Clone(signed), 0), false},
		"a failure":        {wanted, Failure(), false},
		"another question": {wanted, Listed(key, "one"), false},
	} {
		if Answers(one.message, one.reply) != one.good {
			t.Errorf("%s: it is not %v", name, one.good)
		}
	}
	if keys, good := Keys(Listed(key, "one")); !good || len(keys) != 1 || !bytes.Equal(keys[0], key) {
		t.Error("the key did not come back")
	}
}

func FuzzAsk(f *testing.F) {
	f.Add([]byte(`{"message":"Cw==","server":{"name":"a.example","host_key":"AA==","signature":"AA=="}}`))
	key := s("ssh-ed25519", strings.Repeat("k", 32))
	f.Add(wish(key, signIn(strings.Repeat("h", 32), "git", "ssh-connection", "publickey", 1, "ssh-ed25519", key), 0))
	f.Add(wish(key, append([]byte("SSHSIG"), s("git", "", "sha256", strings.Repeat("x", 32))...), 0))
	f.Fuzz(func(t *testing.T, b []byte) {
		_, _ = ReadAsk(bytes.NewReader(b))
		_, _ = ReadAnswer(bytes.NewReader(b))
		_, _ = Keys(b)
		if w := Parse(b); w != nil {
			if w.Git == (w.SignIn != nil) || w.SignIn != nil && !plain(w.SignIn.User, mostUser) {
				t.Errorf("%+v", w)
			}
			(&Server{Name: "a", HostKey: w.Key, Signature: b}).Proves(w.SignIn)
		}
		proved(b, b, b)
	})
}
