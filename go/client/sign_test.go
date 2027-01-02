package client

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"testing"

	"github.com/iRavenIO/aviary/go/line/sign"
)

func sshText(parts ...string) []byte {
	var out []byte
	for _, p := range parts {
		out = append(binary.BigEndian.AppendUint32(out, uint32(len(p))), p...)
	}
	return out
}

func sshKey(t *testing.T) (public []byte, private ed25519.PrivateKey) {
	t.Helper()
	p, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return sshText("ssh-ed25519", string(p)), private
}

// connection asks for the sign-in to a server that signed the connection.
func connection(key []byte, name string, host []byte, by ed25519.PrivateKey) sign.Ask {
	session := make([]byte, 32)
	_, _ = rand.Read(session)
	data := append(append(sshText(string(session)), 50), sshText("git", "ssh-connection", "publickey")...)
	data = append(append(data, 1), sshText("ssh-ed25519", string(key))...)
	return sign.Ask{
		Message: append(append([]byte{13}, sshText(string(key), string(data))...), 0, 0, 0, 0),
		Server:  &sign.Server{Name: name, HostKey: host, Signature: sshText("ssh-ed25519", string(ed25519.Sign(by, session)))},
	}
}

func commit(key []byte) sign.Ask {
	sum := make([]byte, 64)
	_, _ = rand.Read(sum)
	data := append([]byte("SSHSIG"), sshText("git", "", "sha512", string(sum))...)
	return sign.Ask{Message: append(append([]byte{13}, sshText(string(key), string(data))...), 0, 0, 0, 0)}
}

// person answers with the next of the answers and counts what was asked and signed.
type person struct {
	answers []string
	asked   []SignQuestion
	signed  [][]byte
}

func (p *person) signer(key []byte, known HostKnown) *Signer {
	return &Signer{
		Key:   key,
		Known: func(context.Context, string, []byte) HostKnown { return known },
		Ask: func(_ context.Context, q SignQuestion) string {
			p.asked = append(p.asked, q)
			if len(p.answers) == 0 {
				return ""
			}
			a := p.answers[0]
			p.answers = p.answers[1:]
			return a
		},
		Agent: func(_ context.Context, message []byte) ([]byte, error) {
			p.signed = append(p.signed, message)
			return append([]byte{14}, sshText("signature")...), nil
		},
	}
}

func TestASignatureNeedsTheAnswerOfThePerson(t *testing.T) {
	key, _ := sshKey(t)
	host, by := sshKey(t)
	p := &person{answers: []string{AnswerOnce, AnswerDeny, AnswerSession}}
	s := p.signer(key, HostUnknown)
	ctx := context.Background()

	first := connection(key, "git.example", host, by)
	if a := s.judge(ctx, first); len(a.Message) == 0 || a.Scope != sign.Once || !bytes.Equal(p.signed[0], first.Message) {
		t.Fatalf("once: %+v", a)
	}
	if q := p.asked[0]; q.Git || q.User != "git" || q.Host != "git.example" || q.HostChecked || q.HostKey != sign.Fingerprint(host) || q.Key != sign.Fingerprint(key) {
		t.Errorf("the question is %+v", q)
	}
	if a := s.judge(ctx, connection(key, "git.example", host, by)); a.Refused != sign.Denied {
		t.Errorf("an answer for one request held for the next one: %+v", a)
	}
	if a := s.judge(ctx, connection(key, "git.example", host, by)); a.Refused != sign.Denied || len(p.asked) != 2 {
		t.Errorf("the person was asked again after a no: %+v", a)
	}
	// An answer for the session holds for one place. Another server, and a commit, are asked for.
	for range 2 {
		if a := s.judge(ctx, commit(key)); len(a.Message) == 0 || a.Scope != sign.Session {
			t.Errorf("a commit: %+v", a)
		}
	}
	if !p.asked[2].Git || len(p.asked) != 3 {
		t.Errorf("asked: %+v", p.asked)
	}
	other, byOther := sshKey(t)
	if a := s.judge(ctx, connection(key, "git.example", other, byOther)); a.Refused != sign.NoAnswer || len(p.asked) != 4 {
		t.Errorf("the same name with another key: %+v", a)
	}
}

func TestTheWordOfTheGatewayIsNotEnough(t *testing.T) {
	key, _ := sshKey(t)
	foreign, _ := sshKey(t)
	host, by := sshKey(t)
	_, byNobody := sshKey(t)
	ctx := context.Background()
	lied := connection(key, "git.example", host, by)
	lied.Server.Signature = connection(key, "git.example", host, by).Server.Signature
	silent := connection(key, "git.example", host, by)
	silent.Server = nil
	for name, one := range map[string]struct {
		ask   sign.Ask
		known HostKnown
		why   string
	}{
		"another key of the person":          {connection(foreign, "git.example", host, by), HostSame, sign.NotChosen},
		"a commit with another key":          {commit(foreign), HostSame, sign.NotChosen},
		"a server that did not sign":         {connection(key, "git.example", host, byNobody), HostSame, sign.NotKnown},
		"the signature of another one":       {lied, HostSame, sign.NotKnown},
		"no server":                          {silent, HostSame, sign.NotKnown},
		"a name that has another key here":   {connection(key, "git.example", host, by), HostOther, sign.NotKnown},
		"a message that is not for the list": {sign.Ask{Message: []byte{19}}, HostSame, sign.NotKnown},
	} {
		p := &person{answers: []string{AnswerSession}}
		if a := p.signer(key, one.known).judge(ctx, one.ask); a.Refused != one.why || len(p.asked)+len(p.signed) != 0 {
			t.Errorf("%s: %+v, asked %d, signed %d", name, a, len(p.asked), len(p.signed))
		}
	}
	p := &person{}
	a := p.signer(key, HostSame).judge(ctx, sign.Ask{Message: sign.List()})
	if keys, good := sign.Keys(a.Message); !good || len(keys) != 1 || !bytes.Equal(keys[0], key) {
		t.Errorf("the list is %+v", a)
	}
}
