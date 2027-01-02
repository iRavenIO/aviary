// Package runkey reads and makes what a core says about the public keys of a run (section 12.1 of the record
// contract, prefix aviary-run-key/v2; the core's own key has v1), and the identity of a core that a client pins.
//
// A client that seals a secret to a run, or opens a session with its keeper, takes a key of the run from
// here only: a relay in between could put its own key in place. The trust begins with the fingerprint that
// the client got when the place was configured, and with nothing that came along with the statement.
package runkey

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hpke"
	"encoding/base64"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// What a key of a run is for. A key has one use.
const (
	// UseSecret opens secrets that a client sealed to the run.
	UseSecret = "secret"
	// UseLine is the key of av-line, which the Mac of the person checks before it speaks (docs/adr/0025-the-mac-line.md).
	UseLine = "line"
	// UseSession is the key with which the keeper proves itself to a client.
	UseSession = "session"
)

// The algorithm that belongs to each use.
const (
	// AlgSecret is the public key of the HPKE KEM MLKEM1024-P384, in the form of RFC 9180 and its hybrids.
	AlgSecret = "mlkem1024-p384"
	// AlgSession is a key of P-384: X and Y in 96 bytes.
	AlgSession = "ecdsa-p384"
)

const (
	schemaRun       = "aviary-run-key/v2"
	schemaCore      = "aviary-run-key/v1"
	schemaIdentity  = "aviary-core-identity/v1"
	schemaPin       = "aviary-core-keys/v1"
	maxKeys         = 8
	maxStatement    = 65536
	maxNumber       = 1<<53 - 1
	maxCreator      = 1024
	hashName        = "sha384:"
	keysOfAnyCore   = 2
	uncompressedKey = 0x04
)

// MaxLife is the longest time between the making of a statement and its end. A keeper asks again before.
const MaxLife = 24 * time.Hour

// Key is one public key of a run.
type Key struct {
	Use, Alg string
	Public   []byte
}

func (k Key) check() error {
	switch {
	case k.Use == UseSecret && k.Alg == AlgSecret:
		if _, err := hpke.MLKEM1024P384().NewPublicKey(k.Public); err != nil {
			return errors.New("runkey: the key for secrets is not one of MLKEM1024-P384")
		}
		return nil
	case (k.Use == UseSession || k.Use == UseLine) && k.Alg == AlgSession:
		if _, err := ecdsa.ParseUncompressedPublicKey(elliptic.P384(), append([]byte{uncompressedKey}, k.Public...)); err != nil {
			return errors.New("runkey: the key of a session is not one of P-384")
		}
		return nil
	}
	return errors.New("runkey: this use of a key, or this algorithm for it, is not known")
}

// Statement is what a core signs: these are the keys of this run, held by this keeper, until then.
type Statement struct {
	Sender, Run string
	// Request is `sha384:` and the hex of the SHA-384 of the exact bytes of the body that created the run. Without it
	// a relay could show a client the id and the true key of another run. Empty: the run was not created by a
	// request, and then nobody seals to it.
	Request string
	// Creator is who made the run, by the name that the place stamped on it. Somebody else who sends the same request
	// has another name. It stands in the statement together with Request, or not at all.
	Creator string
	// Keeper is the number of the keeper that asked.
	Keeper        int64
	Made, Expires time.Time
	Keys          []Key
}

// Check says why a statement is not one that a core signs.
func (s Statement) Check() error {
	switch {
	case s.Sender == "" || !record.IsRunID(s.Run) || s.Keeper < 1 || s.Keeper > maxNumber:
		return errors.New("runkey: the statement names no sender, run or keeper")
	case !s.Expires.After(s.Made) || s.Expires.Sub(s.Made) > MaxLife:
		return fmt.Errorf("runkey: a statement holds for more than nothing and at most %s", MaxLife)
	case len(s.Keys) == 0 || len(s.Keys) > maxKeys:
		return fmt.Errorf("runkey: a statement has 1 to %d keys", maxKeys)
	}
	if s.Request != "" && !IsDigest(s.Request) {
		return errors.New("runkey: the digest of the request has another form")
	}
	if (s.Request == "") != (s.Creator == "") || len(s.Creator) > maxCreator {
		return errors.New("runkey: a statement has the request and who sent it, or neither")
	}
	uses := map[string]bool{}
	for _, key := range s.Keys {
		if err := key.check(); err != nil {
			return err
		}
		if uses[key.Use] {
			return errors.New("runkey: two keys have one use")
		}
		uses[key.Use] = true
	}
	return nil
}

// KeyValues gives keys as they stand in a statement and in the request for one.
func KeyValues(keys []Key) record.Value {
	items := make([]record.Value, 0, len(keys))
	for _, key := range keys {
		items = append(items, record.ObjectValue(record.Field("use", record.TextValue(key.Use)),
			record.Field("alg", record.TextValue(key.Alg)), record.Field("public", encoded(key.Public))))
	}
	return record.ArrayValue(items...)
}

// KeysOf reads what [KeyValues] wrote. It does not look into the keys: [Statement.Check] does.
func KeysOf(list record.Value) ([]Key, error) {
	if list.Kind() != record.Array || len(list.Items()) > maxKeys {
		return nil, errForm
	}
	keys := make([]Key, 0, len(list.Items()))
	for _, item := range list.Items() {
		use, hasUse := item.Get("use").Text()
		alg, hasAlg := item.Get("alg").Text()
		public, hasPublic := decoded(item.Get("public"))
		if len(item.Members()) != 3 || !hasUse || !hasAlg || !hasPublic {
			return nil, errForm
		}
		keys = append(keys, Key{Use: use, Alg: alg, Public: public})
	}
	return keys, nil
}

var errForm = errors.New("runkey: the text does not have the form of this version")

// Sign makes the signed statement.
func Sign(s Statement, signers ...record.Signer) ([]byte, error) {
	if err := s.Check(); err != nil {
		return nil, err
	}
	members := []record.Member{
		record.Field("schema", record.TextValue(schemaRun)),
		record.Field("device_id", record.TextValue(s.Sender)),
		record.Field("run_id", record.TextValue(s.Run)),
		record.Field("keeper", record.WholeValue(s.Keeper)),
		record.Field("ts", record.WholeValue(s.Made.UnixMicro())),
		record.Field("expires", record.WholeValue(s.Expires.UnixMicro())),
		record.Field("keys", KeyValues(s.Keys))}
	if s.Request != "" {
		members = append(members, record.Field("request_digest", record.TextValue(s.Request)), record.Field("created_by", record.TextValue(s.Creator)))
	}
	return record.Sign(record.PrefixRunKeyV2, record.ObjectValue(members...), signers...)
}

// IsDigest is true for `sha384:` and 96 lower-case hex digits.
func IsDigest(text string) bool {
	digits, is := strings.CutPrefix(text, hashName)
	return is && len(digits) == 96 && strings.Trim(digits, "0123456789abcdef") == ""
}

// DigestOfRequest gives the digest of the body of a create, over the bytes as they were sent.
func DigestOfRequest(body []byte) string { return hashName + record.DigestOf(body).SHA384 }

// Want is what the caller knows before it reads a statement.
type Want struct {
	// Run is the run that the caller means.
	Run string
	// Request is [DigestOfRequest] of what the caller itself sent to create the run, never something that came from
	// the other side. Empty: the caller did not create it. Then the statement has no key for secrets.
	Request string
	// Creator is the name under which the caller creates runs at this place, from its own configuration or from the API
	// server, never from a relay. Without it the statement has no key for secrets either.
	Creator string
	// Keys are the seal keys of the core, from an [Identity] that fitted the pinned fingerprint.
	Keys record.Keys
	Now  time.Time
	// Keeper is the lowest number that is still good, for example the one of the last statement. 0: any.
	Keeper int64
}

// ErrExpired: the statement was good once.
var ErrExpired = errors.New("runkey: the statement about the keys of the run has expired")

// Open checks a signed statement. Both signatures are asked for, whatever the statement says of itself.
func Open(signed []byte, want Want) (Statement, error) {
	if len(signed) > maxStatement {
		return Statement{}, errForm
	}
	body, err := record.Open(record.PrefixRunKeyV2, signed, record.PolicyHybrid, want.Keys)
	if err != nil {
		return Statement{}, err
	}
	var s Statement
	var has [5]bool
	s.Sender, has[0] = body.Get("device_id").Text()
	s.Run, has[1] = body.Get("run_id").Text()
	s.Keeper, has[2] = body.Get("keeper").Whole()
	made, hasMade := body.Get("ts").Whole()
	expires, hasExpires := body.Get("expires").Whole()
	has[3], has[4] = hasMade, hasExpires
	if s.Keys, err = KeysOf(body.Get("keys")); err != nil {
		return Statement{}, err
	}
	members := 7
	if request, creator := body.Get("request_digest"), body.Get("created_by"); request.Kind() != record.Absent || creator.Kind() != record.Absent {
		members += 2
		s.Request, _ = request.Text()
		if s.Creator, _ = creator.Text(); s.Request == "" || s.Creator == "" {
			return Statement{}, errForm
		}
	}
	if has != [5]bool{true, true, true, true, true} || len(body.Members()) != members {
		return Statement{}, errForm
	}
	s.Made, s.Expires = time.UnixMicro(made), time.UnixMicro(expires)
	switch err := s.Check(); {
	case err != nil:
		return Statement{}, err
	case s.Run != want.Run:
		return Statement{}, errors.New("runkey: the statement is about another run")
	case s.Keeper < want.Keeper:
		return Statement{}, errors.New("runkey: the statement is from an older keeper")
	case !want.Now.Before(s.Expires):
		return Statement{}, ErrExpired
	case want.Request != "" && s.Request != want.Request:
		return Statement{}, errors.New("runkey: the statement is about a run that another request created")
	case want.Creator != "" && s.Creator != want.Creator:
		return Statement{}, errors.New("runkey: the statement is about a run that somebody else created")
	case want.Request == "" || want.Creator == "":
		s.Keys = slices.DeleteFunc(s.Keys, func(k Key) bool { return k.Use == UseSecret || k.Use == UseLine })
	}
	return s, nil
}

// Identity is what a core shows of itself: its sender id and the public halves of its seal keys. It proves
// nothing. Whoever reads one compares its fingerprint with the one that he pinned.
type Identity struct {
	// Sender is empty in the file for clients, since a restore changes it and not the keys. A core that proves itself
	// always names it.
	Sender string
	Keys   []record.PublicKey
}

// Fingerprint stands for the seal keys, both together, in the status of a ClusterPolicy and in the
// configuration of a client. The sender is not part of it: after a restore a core has a new sender and the
// same keys.
func (i Identity) Fingerprint() string {
	ids := make([]record.Member, 0, len(i.Keys))
	for _, key := range i.Keys {
		ids = append(ids, record.Field(key.Algorithm(), record.TextValue(key.ID())))
	}
	text, err := record.ObjectValue(append(ids, record.Field("schema", record.TextValue(schemaPin)))...).Canonical()
	if err != nil {
		return ""
	}
	return hashName + record.DigestOf(text).SHA384
}

func (i Identity) check() error {
	if len(i.Keys) != keysOfAnyCore || i.Keys[0].Algorithm() != record.AlgMLDSA87 || i.Keys[1].Algorithm() != record.AlgECDSAP384 {
		return errors.New("runkey: a core has one key of ML-DSA-87 and then one of P-384")
	}
	return nil
}

// Bytes gives the text that [ReadIdentity] reads.
func (i Identity) Bytes() ([]byte, error) {
	if err := i.check(); err != nil {
		return nil, err
	}
	keys := make([]record.Value, 0, len(i.Keys))
	for _, key := range i.Keys {
		keys = append(keys, record.ObjectValue(record.Field("alg", record.TextValue(key.Algorithm())),
			record.Field("public_key", encoded(key.Raw()))))
	}
	members := []record.Member{record.Field("schema", record.TextValue(schemaIdentity)), record.Field("keys", record.ArrayValue(keys...))}
	if i.Sender != "" {
		members = append(members, record.Field("device_id", record.TextValue(i.Sender)))
	}
	return record.ObjectValue(members...).Canonical()
}

// ReadIdentity reads an identity and refuses one that does not have the pinned fingerprint.
func ReadIdentity(text []byte, fingerprint string) (Identity, error) {
	value, err := record.Parse(text, maxStatement)
	if err != nil {
		return Identity{}, err
	}
	name, _ := value.Get("schema").Text()
	sender, members := "", 2
	if given := value.Get("device_id"); given.Kind() != record.Absent {
		members++
		if sender, _ = given.Text(); sender == "" {
			return Identity{}, errForm
		}
	}
	if name != schemaIdentity || len(value.Members()) != members {
		return Identity{}, errForm
	}
	out := Identity{Sender: sender}
	for _, item := range value.Get("keys").Items() {
		alg, _ := item.Get("alg").Text()
		raw, ok := decoded(item.Get("public_key"))
		if !ok || len(item.Members()) != 2 {
			return Identity{}, errForm
		}
		key, err := record.NewPublicKey(alg, raw)
		if err != nil {
			return Identity{}, err
		}
		out.Keys = append(out.Keys, key)
	}
	if err := out.check(); err != nil {
		return Identity{}, err
	}
	if fingerprint == "" || out.Fingerprint() != fingerprint {
		return Identity{}, errors.New("runkey: the core does not have the fingerprint that was pinned")
	}
	return out, nil
}

func encoded(data []byte) record.Value {
	return record.TextValue(base64.StdEncoding.EncodeToString(data))
}

// decoded reads the one base64 text that stands for the bytes.
func decoded(value record.Value) ([]byte, bool) {
	text, ok := value.Text()
	data, err := base64.StdEncoding.Strict().DecodeString(text)
	if !ok || err != nil || !bytes.Equal([]byte(base64.StdEncoding.EncodeToString(data)), []byte(text)) {
		return nil, false
	}
	return slices.Clip(data), true
}
