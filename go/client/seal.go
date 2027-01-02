package client

import (
	"crypto/hpke"
	"encoding/base64"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

const (
	encBytes    = 1665 // the public key and the encapsulated key of MLKEM1024-P384
	tagBytes    = 16
	mostSecret  = 65536 - tagBytes
	mostKeyLife = 24 * time.Hour
	sealInfo    = "aviary-secret/v1\n"
)

func bytesOf(value record.Value) ([]byte, bool) {
	text, ok := value.Text()
	if !ok {
		return nil, false
	}
	data, err := base64.StdEncoding.DecodeString(text)
	return data, err == nil && base64.StdEncoding.EncodeToString(data) == text
}

// signedKey is the answer of getSealingKey.
type signedKey struct {
	Statement  []byte `json:"statement"`
	Signatures []struct {
		Alg       string `json:"alg"`
		KeyID     string `json:"key_id"`
		Signature []byte `json:"signature"`
	} `json:"signatures"`
}

var errKey = errors.New("no secret is sent: the core did not sign this key for this run")

// check gives the statement about the keys of this run. Both signatures are checked with the keys that were
// pinned, before anything of the statement is believed.
func (k signedKey) check(core *Core, run, asked, caller string, now time.Time) (record.Value, error) {
	if core == nil {
		return record.Value{}, errors.New("no secret is sent: the place has no fingerprint, so nobody can tell whose key this is")
	}
	if caller == "" {
		return record.Value{}, errors.New("no secret is sent: the file of the place does not say under which name you create runs (created_by)")
	}
	body, err := record.Parse(k.Statement, 16384)
	if err != nil || body.Kind() != record.Object || body.Get("signatures").Kind() != record.Absent {
		return record.Value{}, errKey
	}
	var list []record.Value
	for _, s := range k.Signatures {
		list = append(list, record.ObjectValue(record.Field("alg", record.TextValue(strings.ToLower(s.Alg))),
			record.Field("key_id", record.TextValue(s.KeyID)), record.Field("sig", record.TextValue(base64.StdEncoding.EncodeToString(s.Signature)))))
	}
	signed, err := record.ObjectValue(append(slices.Clone(body.Members()), record.Field("signatures", record.ArrayValue(list...)))...).Canonical()
	if err != nil {
		return record.Value{}, errKey
	}
	if body, err = record.Open(record.PrefixRunKeyV2, signed, record.PolicyHybrid, core.keys); err != nil {
		return record.Value{}, errKey
	}
	about, _ := body.Get("run_id").Text()
	request, _ := body.Get("request_digest").Text()
	creator, _ := body.Get("created_by").Text()
	made, hasMade := body.Get("ts").Whole()
	expires, hasEnd := body.Get("expires").Whole()
	keeper, hasKeeper := body.Get("keeper").Whole()
	from, to := time.UnixMicro(made), time.UnixMicro(expires)
	if about != run || asked == "" || request != asked || creator != caller || !hasMade || !hasEnd || !hasKeeper || keeper < 1 || !to.After(from) || to.Sub(from) > mostKeyLife {
		return record.Value{}, errKey
	}
	if !now.Before(to) {
		return record.Value{}, errors.New("no secret is sent: the signature on the key of the run has expired")
	}
	return body, nil
}

// sealingKey gives the key to which secrets are sealed, out of a statement that was checked.
func sealingKey(body record.Value) (found hpke.PublicKey, err error) {
	for _, key := range body.Get("keys").Items() {
		if use, _ := key.Get("use").Text(); use != "secret" {
			continue
		}
		alg, _ := key.Get("alg").Text()
		raw, ok := bytesOf(key.Get("public"))
		if alg != "mlkem1024-p384" || !ok || found != nil {
			return nil, errKey
		}
		if found, err = hpke.MLKEM1024P384().NewPublicKey(raw); err != nil {
			return nil, errKey
		}
	}
	if found == nil {
		return nil, errKey
	}
	return found, nil
}

// sealed is the body of putSecret.
type sealed struct {
	Enc        []byte `json:"enc"`
	Ciphertext []byte `json:"ciphertext"`
}

// secretInfo binds a value to one run and to the secret as it was asked for: its name and its hosts.
func secretInfo(run string, secret Secret) ([]byte, error) {
	text, err := json.Marshal(secret)
	if err != nil {
		return nil, err
	}
	value, err := record.ParsePlain(text, maxFile)
	if err != nil {
		return nil, err
	}
	canonical, err := record.ObjectValue(record.Field("run_id", record.TextValue(run)), record.Field("secret", value)).Canonical()
	return append([]byte(sealInfo), canonical...), err
}

func seal(key hpke.PublicKey, run string, secret Secret, value []byte) (sealed, error) {
	if len(value) == 0 || len(value) > mostSecret {
		return sealed{}, errors.New("a secret has 1 to 65,520 bytes")
	}
	info, err := secretInfo(run, secret)
	if err != nil {
		return sealed{}, err
	}
	text, err := hpke.Seal(key, hpke.HKDFSHA384(), hpke.AES256GCM(), info, value)
	if err != nil || len(text) != encBytes+len(value)+tagBytes {
		return sealed{}, errors.New("a secret could not be sealed")
	}
	return sealed{Enc: text[:encBytes], Ciphertext: text[encBytes:]}, nil
}
