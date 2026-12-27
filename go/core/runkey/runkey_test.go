package runkey

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hpke"
	"crypto/rand"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

const run = "run_01HZ0000000000000000000000"

var made = time.Date(2027, 1, 2, 3, 4, 5, 0, time.UTC)

func must[T any](value T, err error) T {
	if err != nil {
		panic(err)
	}
	return value
}

func signers(t *testing.T) ([]record.Signer, Identity) {
	t.Helper()
	seed, number := make([]byte, 32), make([]byte, 48)
	_, _ = rand.Read(seed)
	_, _ = rand.Read(number[1:])
	out := []record.Signer{must(record.NewSigner(record.AlgMLDSA87, seed)), must(record.NewSigner(record.AlgECDSAP384, number))}
	return out, Identity{Sender: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10", Keys: []record.PublicKey{out[0].Public(), out[1].Public()}}
}

func statement() Statement {
	secret := must(hpke.MLKEM1024P384().GenerateKey())
	session := must(ecdsa.GenerateKey(elliptic.P384(), rand.Reader))
	return Statement{Sender: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10", Run: run, Request: DigestOfRequest([]byte("mine")), Creator: "alice", Keeper: 3, Made: made, Expires: made.Add(time.Hour),
		Keys: []Key{{UseSecret, AlgSecret, secret.PublicKey().Bytes()},
			{UseSession, AlgSession, must(session.PublicKey.Bytes())[1:]}}}
}

func TestAClientTakesOnlyTheRightStatement(t *testing.T) {
	keys, identity := signers(t)
	strangers, _ := signers(t)
	want := Want{Run: run, Request: DigestOfRequest([]byte("mine")), Creator: "alice", Keys: record.KeysOf(identity.Keys...), Now: made.Add(time.Minute), Keeper: 3}
	good := must(Sign(statement(), keys...))
	got, err := Open(good, want)
	if err != nil || got.Keeper != 3 || !got.Expires.Equal(made.Add(time.Hour)) ||
		len(got.Keys) != 2 || len(got.Keys[0].Public) != 1665 || got.Keys[1].Use != UseSession {
		t.Fatalf("%+v %v", got, err)
	}
	refused := func(name string, signed []byte, want Want) {
		t.Helper()
		if _, err := Open(signed, want); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
	other := want
	other.Run = "run_01HZ0000000000000000000001"
	refused("another run", good, other)
	other = want
	other.Keeper = 4
	refused("an older keeper", good, other)
	refused("the keys of a stranger", must(Sign(statement(), strangers...)), want)
	refused("the classical signature alone", must(Sign(statement(), keys[1])), want)
	refused("the other signature alone", must(Sign(statement(), keys[0])), want)
	refused("a changed byte", bytes.Replace(good, []byte(`"keeper":3`), []byte(`"keeper":4`), 1), want)
	other = want
	other.Now = made.Add(time.Hour)
	if _, err := Open(good, other); !errors.Is(err, ErrExpired) {
		t.Errorf("at its end: %v", err)
	}
	// A relay shows the run of another client, whose keys and signatures are true.
	other = want
	other.Request = DigestOfRequest([]byte("mine "))
	refused("a run of another request", good, other)
	// Mallory copied the request of Alice into a run of his own. The place stamped his name on it.
	copied := statement()
	copied.Creator = "mallory"
	refused("a copy of the request by somebody else", must(Sign(copied, keys...)), want)
	other = want
	other.Creator = ""
	if got, err := Open(must(Sign(copied, keys...)), other); err != nil || len(got.Keys) != 1 || got.Keys[0].Use != UseSession {
		t.Error("whoever does not know its own name has a key to seal to", got.Keys, err)
	}
	other = want
	none := statement()
	none.Request, none.Creator = "", ""
	refused("a run that no request created", must(Sign(none, keys...)), want)
	for _, text := range [][]byte{good, must(Sign(none, keys...))} {
		other.Request, other.Creator = "", ""
		if got, err := Open(text, other); err != nil || len(got.Keys) != 1 || got.Keys[0].Use != UseSession {
			t.Error("whoever did not create the run has a key to seal to", got.Keys, err)
		}
	}
	// What a core signed before this rule stood under the old prefix. It has no digest, and nobody finds out later.
	body := must(record.Parse(must(Sign(none, keys...)), maxStatement))
	var members []record.Member
	for _, m := range body.Members() {
		if m.Name != "signatures" && m.Name != "schema" {
			members = append(members, m)
		}
	}
	old := record.ObjectValue(append(members, record.Field("schema", record.TextValue(schemaCore)))...)
	refused("a statement of the first form", must(record.Sign(record.PrefixRunKey, old, keys...)), want)
	other.Request, other.Creator = "", ""
	refused("a statement of the first form, for somebody else", must(record.Sign(record.PrefixRunKey, old, keys...)), other)
	// A seal of the same keys is never a statement.
	seal := record.Seal{DeviceID: identity.Sender, Scope: record.ScopeRun, RunID: run, Head: record.HashOf(nil), Seq: 1,
		Ts: made.UnixMicro(), Policy: record.PolicyHybrid}
	refused("a seal", must(seal.Sign(keys...)), want)
}

func TestACoreSignsNoWrongStatement(t *testing.T) {
	keys, _ := signers(t)
	for name, change := range map[string]func(*Statement){
		"a digest of another form": func(s *Statement) { s.Request = "sha384:" + strings.Repeat("A", 96) },
		"a request of nobody":      func(s *Statement) { s.Creator = "" },
		"a creator of nothing":     func(s *Statement) { s.Request = "" },
		"no run":                   func(s *Statement) { s.Run = "../run" },
		"no number":                func(s *Statement) { s.Keeper = 0 },
		"over a day":               func(s *Statement) { s.Expires = s.Made.Add(MaxLife + 1) },
		"no time":                  func(s *Statement) { s.Expires = s.Made },
		"no key":                   func(s *Statement) { s.Keys = nil },
		"one use twice":            func(s *Statement) { s.Keys = append(s.Keys, s.Keys[0]) },
		"a cut key":                func(s *Statement) { s.Keys[0].Public = s.Keys[0].Public[1:] },
		"a point off it":           func(s *Statement) { s.Keys[1].Public = make([]byte, 96) },
		"a foreign alg":            func(s *Statement) { s.Keys[0].Alg = AlgSession },
	} {
		s := statement()
		change(&s)
		if _, err := Sign(s, keys...); err == nil {
			t.Errorf("%s was signed", name)
		}
	}
}

func TestAnIdentityNeedsItsFingerprint(t *testing.T) {
	_, mine := signers(t)
	_, other := signers(t)
	text := must(mine.Bytes())
	got, err := ReadIdentity(text, mine.Fingerprint())
	if err != nil || got.Fingerprint() != mine.Fingerprint() || got.Sender != mine.Sender {
		t.Fatal(got, err)
	}
	file := mine
	file.Sender = ""
	text = must(file.Bytes())
	if got, err = ReadIdentity(text, mine.Fingerprint()); err != nil || got.Sender != "" || bytes.Contains(text, []byte("device_id")) {
		t.Error("the file for clients", got, err)
	}
	// Such a file never stands for a core that proves itself.
	session := statement().Keys[1].Public
	keys, own := signers(t)
	signed := must(SignCore(CoreStatement{Sender: own.Sender, Made: made, Expires: made.Add(time.Hour), Public: session}, keys...))
	own.Sender = ""
	if _, err := OpenCore(signed, own, made); err == nil {
		t.Error("a proof without a sender was taken")
	}
	if _, err := ReadIdentity(bytes.Replace(text, []byte(`{"keys"`), []byte(`{"device_id":"","keys"`), 1), mine.Fingerprint()); err == nil {
		t.Error("an empty sender was taken")
	}
	text = must(mine.Bytes())
	for _, pinned := range []string{"", other.Fingerprint()} {
		if _, err := ReadIdentity(text, pinned); err == nil {
			t.Errorf("the fingerprint %q was taken", pinned)
		}
	}
	mixed := Identity{Sender: mine.Sender, Keys: []record.PublicKey{mine.Keys[0], other.Keys[1]}}
	if _, err := ReadIdentity(must(mixed.Bytes()), mine.Fingerprint()); err == nil {
		t.Error("one key of somebody else was taken")
	}
}

// The core's word about itself is never one about a run, and the other way round.
func TestTheCoresOwnKeyIsNoKeyOfARun(t *testing.T) {
	keys, identity := signers(t)
	strangers, other := signers(t)
	session := statement().Keys[1].Public
	s := CoreStatement{Sender: identity.Sender, Made: made, Expires: made.Add(time.Hour), Public: session}
	good := must(SignCore(s, keys...))
	now := made.Add(time.Minute)
	if got, err := OpenCore(good, identity, now); err != nil || !bytes.Equal(got.Public, session) {
		t.Fatal(got, err)
	}
	if _, err := Open(good, Want{Run: run, Keys: record.KeysOf(identity.Keys...), Now: now}); err == nil {
		t.Error("the core's key was taken for one of a run")
	}
	elsewhere := identity
	elsewhere.Sender = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11"
	for name, try := range map[string]struct {
		signed []byte
		core   Identity
		now    time.Time
	}{
		"the statement of a keeper": {must(Sign(statement(), keys...)), identity, now},
		"another core":              {must(SignCore(s, strangers...)), identity, now},
		"another pin":               {good, other, now},
		"another sender":            {good, elsewhere, now},
		"one signature":             {must(SignCore(s, keys[0])), identity, now},
		"past its end":              {good, identity, made.Add(time.Hour)},
		"something behind it":       {append(bytes.Clone(good), ' '), identity, now},
	} {
		if _, err := OpenCore(try.signed, try.core, try.now); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
	for name, change := range map[string]func(*CoreStatement){
		"no sender": func(s *CoreStatement) { s.Sender = "" },
		"no end":    func(s *CoreStatement) { s.Expires = s.Made },
		"too long":  func(s *CoreStatement) { s.Expires = s.Made.Add(MaxLife + 1) },
		"no key":    func(s *CoreStatement) { s.Public = make([]byte, 96) },
	} {
		wrong := s
		change(&wrong)
		if _, err := SignCore(wrong, keys...); err == nil {
			t.Errorf("%s was signed", name)
		}
	}
	// A keeper cannot have the core's own key signed as one of its run.
	asked := statement()
	asked.Keys = []Key{{Use: UseCore, Alg: AlgSession, Public: session}}
	if _, err := Sign(asked, keys...); err == nil {
		t.Error("a statement of a run has the core's key")
	}
}
