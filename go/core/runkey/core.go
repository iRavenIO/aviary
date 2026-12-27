package runkey

import (
	"errors"
	"fmt"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// UseCore is the key with which the core itself proves who it is, to a keeper and to a client. It stands in a
// [CoreStatement] only: a statement about a run never has it.
const UseCore = "core"

// CoreStatement is what a core signs about its own key of TLS. It names no run and no keeper, so it is never
// taken for a [Statement], nor the other way round.
type CoreStatement struct {
	Sender        string
	Made, Expires time.Time
	// Public is X and Y of a key of P-384, 96 bytes.
	Public []byte
}

// Check says why a statement is not one that a core signs.
func (s CoreStatement) Check() error {
	switch {
	case s.Sender == "":
		return errors.New("runkey: the statement names no sender")
	case !s.Expires.After(s.Made) || s.Expires.Sub(s.Made) > MaxLife:
		return fmt.Errorf("runkey: a statement holds for more than nothing and at most %s", MaxLife)
	}
	return Key{Use: UseSession, Alg: AlgSession, Public: s.Public}.check()
}

// SignCore makes the signed statement.
func SignCore(s CoreStatement, signers ...record.Signer) ([]byte, error) {
	if err := s.Check(); err != nil {
		return nil, err
	}
	return record.Sign(record.PrefixRunKey, record.ObjectValue(
		record.Field("schema", record.TextValue(schemaCore)),
		record.Field("device_id", record.TextValue(s.Sender)),
		record.Field("ts", record.WholeValue(s.Made.UnixMicro())),
		record.Field("expires", record.WholeValue(s.Expires.UnixMicro())),
		record.Field("keys", KeyValues([]Key{{Use: UseCore, Alg: AlgSession, Public: s.Public}}))), signers...)
}

// OpenCore checks a signed statement of the core with this identity.
func OpenCore(signed []byte, core Identity, now time.Time) (CoreStatement, error) {
	if len(signed) > maxStatement {
		return CoreStatement{}, errForm
	}
	body, err := record.Open(record.PrefixRunKey, signed, record.PolicyHybrid, record.KeysOf(core.Keys...))
	if err != nil {
		return CoreStatement{}, err
	}
	sender, hasSender := body.Get("device_id").Text()
	made, hasMade := body.Get("ts").Whole()
	expires, hasExpires := body.Get("expires").Whole()
	keys, err := KeysOf(body.Get("keys"))
	if err != nil {
		return CoreStatement{}, err
	}
	if !hasSender || !hasMade || !hasExpires || len(body.Members()) != 5 || len(keys) != 1 || keys[0].Use != UseCore || keys[0].Alg != AlgSession {
		return CoreStatement{}, errForm
	}
	s := CoreStatement{Sender: sender, Made: time.UnixMicro(made), Expires: time.UnixMicro(expires), Public: keys[0].Public}
	switch err := s.Check(); {
	case err != nil:
		return CoreStatement{}, err
	case s.Sender != core.Sender:
		return CoreStatement{}, errors.New("runkey: the statement is from another sender")
	case !now.Before(s.Expires):
		return CoreStatement{}, ErrExpired
	}
	return s, nil
}
