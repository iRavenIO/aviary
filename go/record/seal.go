package record

import (
	"errors"
	"slices"
)

// The scopes of a seal: a run, or the installation log.
const (
	ScopeRun     = "run"
	ScopeInstall = "install"
)

// Seal names how far a chain reached and what its head was. It says that the records up to Seq are
// the ones that the holder of the keys sealed, and nothing about records after it.
type Seal struct {
	DeviceID string
	// Scope is ScopeRun or ScopeInstall.
	Scope string
	// RunID is there exactly for ScopeRun.
	RunID string
	// Head is the hash of the record at Seq, or of the entry of the installation log with that id.
	Head Hash
	Seq  int64
	// Ts is the word of the sender, in microseconds. It proves no time.
	Ts int64
	// Policy is what the sender aimed at. It never lowers what a verifier asks for.
	Policy SealPolicy
}

func (s Seal) check() error {
	switch {
	case s.Scope != ScopeRun && s.Scope != ScopeInstall:
		return errors.New("record: the scope of a seal is run or install")
	case s.Scope == ScopeInstall && s.RunID != "":
		return errors.New("record: a seal of the installation log names no run")
	case s.Seq < 0 || s.Seq > maxWhole || s.Ts < -maxWhole || s.Ts > maxWhole:
		return errors.New("record: a number of a seal is out of range")
	case !s.Policy.Known():
		return errors.New("record: the policy of a seal is hybrid or pq")
	}
	return nil
}

// Sign makes the canonical bytes of the seal. A log wants both algorithms, ML-DSA-87 first. The bytes
// are never the same twice, so a seal is named by its scope, run, seq and head.
func (s Seal) Sign(signers ...Signer) ([]byte, error) {
	if err := s.check(); err != nil {
		return nil, err
	}
	members := []Member{
		Field("schema", TextValue(PrefixSeal.schema())),
		Field("device_id", TextValue(s.DeviceID)),
		Field("scope", TextValue(s.Scope)),
		Field("head", TextValue(s.Head.String())),
		Field("seq", WholeValue(s.Seq)),
		Field("ts", WholeValue(s.Ts)),
		Field("policy", TextValue(string(s.Policy))),
	}
	if s.Scope == ScopeRun {
		members = append(members, Field("run_id", TextValue(s.RunID)))
	}
	signed, err := Sign(PrefixSeal, ObjectValue(members...), signers...)
	if len(signed) > MaxSeal {
		return nil, errors.New("record: a seal has at most 65,536 bytes")
	}
	return signed, err
}

// MaxSeal is the most bytes that a seal has. An honest one has about 7,000.
const MaxSeal = 65536

// OpenSeal checks the bytes of a seal by section 8 of the contract. See [Open] on the keys.
func OpenSeal(signed []byte, policy SealPolicy, keys Keys) (Seal, error) {
	return openSeal(signed, policy, keys, PublicKey.verify)
}

func openSeal(signed []byte, policy SealPolicy, keys Keys, verify verifier) (Seal, error) {
	var seal Seal
	_, err := open(PrefixSeal, signed, MaxSeal, policy, keys, verify, func(body Value) (err error) {
		seal, err = sealOf(body)
		return err
	})
	if err != nil {
		return Seal{}, err
	}
	return seal, nil
}

func sealOf(body Value) (Seal, error) {
	allowed := []string{"schema", "device_id", "scope", "run_id", "head", "seq", "ts", "policy"}
	for _, m := range body.Members() {
		if !slices.Contains(allowed, m.Name) {
			return Seal{}, errMalformed
		}
	}
	var s Seal
	var ok [6]bool
	s.DeviceID, ok[0] = body.Get("device_id").Text()
	s.Scope, ok[1] = body.Get("scope").Text()
	head, _ := body.Get("head").Text()
	s.Head, ok[2] = ParseHash(head)
	s.Seq, ok[3] = body.Get("seq").Whole()
	s.Ts, ok[4] = body.Get("ts").Whole()
	policy, hasPolicy := body.Get("policy").Text()
	s.Policy, ok[5] = SealPolicy(policy), hasPolicy
	var named bool
	s.RunID, named = body.Get("run_id").Text()
	if ok != [6]bool{true, true, true, true, true, true} ||
		named != (s.Scope == ScopeRun) || named != (body.Get("run_id").kind != Absent) {
		return Seal{}, errMalformed
	}
	return s, s.check()
}

// claimOf reads which scope and seq a seal claims that failed. It only gives the fault a place.
func claimOf(signed []byte) (install bool, seq *int64) {
	value, err := Parse(signed, MaxLine)
	if err != nil {
		return false, nil
	}
	if number, ok := value.Get("seq").Whole(); ok {
		seq = &number
	}
	return value.Get("scope").is(ScopeInstall), seq
}
