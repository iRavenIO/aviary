package inject

import (
	"crypto/hpke"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// sealInfo begins what a sealed value is bound to (api/run/v1, putSecret).
const sealInfo = "aviary-secret/v1\n"

// sealed are the values that clients sealed to this injector, until the slots take them (ADR 0022).
type sealed struct {
	run  string
	ways map[SignIn]SignInUse
	key  hpke.PrivateKey // nil until the keeper asks for it
	held map[string]sealedValue
}

// SignIn names a way of an agent to sign in: the slot and the choice of its definition.
type SignIn struct{ Slot, Choice string }

// SignInUse is where the value of such a way goes.
type SignInUse struct {
	Host, Header, Format string
	// Named says that the one who seals the value names its host: a model gateway, which no definition knows.
	Named bool
}

// sealedValue is an opened value with what the client opened it for.
type sealedValue struct {
	value                []byte
	host, header, prefix string
}

// makeKey makes the key pair and gives the public half. There is one for the whole run.
func (s *sealed) makeKey() (wire.SealingKey, error) {
	if s.key != nil {
		return wire.SealingKey{}, fmt.Errorf("%w: a second key for secrets is asked for", ErrControlFrame)
	}
	key, err := hpke.MLKEM1024P384().GenerateKey()
	if err != nil {
		return wire.SealingKey{}, fmt.Errorf("inject: no key for secrets: %w", err)
	}
	s.key, s.held = key, map[string]sealedValue{}
	return wire.SealingKey{Public: base64.StdEncoding.EncodeToString(key.PublicKey().Bytes())}, nil
}

// take opens one value. Its binding is made here, from the id of this injector's run, so a value for another run, name,
// host, header or format does not open. An error is a fault of the keeper. A value that does not open, or that no header
// can carry, is none, and the answer does not tell the two apart.
func (s *sealed) take(m wire.SealedSecret) (wire.SecretOpened, error) {
	refuse := func(why string) (wire.SecretOpened, error) {
		return wire.SecretOpened{}, fmt.Errorf("%w: sealed-secret: %s", ErrControlFrame, why)
	}
	if s.key == nil {
		return refuse("it came before a key was asked for")
	}
	var about struct {
		Name string `json:"name"`
		Use  struct {
			Hosts    []string `json:"hosts"`
			Header   string   `json:"header"`
			Format   string   `json:"format"`
			Variable string   `json:"variable"`
			Slot     string   `json:"slot"`
			Choice   string   `json:"choice"`
		} `json:"use"`
	}
	d := json.NewDecoder(strings.NewReader(m.For))
	d.DisallowUnknownFields()
	if d.Decode(&about) != nil || d.InputOffset() != int64(len(m.For)) {
		return refuse("the secret does not have its form")
	}
	// A client can name a way of an agent to sign in. Where its value goes stands in the definition that came with this
	// program, and not in the word of the keeper.
	if way := (SignIn{about.Use.Slot, about.Use.Choice}); way != (SignIn{}) {
		use, known := s.ways[way]
		if !known || !use.Named && len(about.Use.Hosts) > 0 || about.Use.Header != "" || about.Use.Format != "" || about.Use.Variable != "" {
			return refuse("the secret has no such way to sign in")
		}
		about.Use.Header, about.Use.Format = use.Header, use.Format
		if !use.Named {
			about.Use.Hosts = []string{use.Host}
		}
	}
	host := ""
	if len(about.Use.Hosts) == 1 {
		name, addr, err := policy.CanonicalHost(about.Use.Hosts[0])
		if err == nil && !addr.IsValid() {
			host = name
		}
	}
	if host == "" {
		return refuse("the secret does not have one host")
	}
	prefix, after, found := strings.Cut(about.Use.Format, "{secret}")
	if about.Use.Format != "" && (!found || after != "") {
		return refuse("the format has no text before {secret} alone")
	}
	answer := wire.SecretOpened{Slot: about.Name}
	if answer.Validate() != nil {
		return refuse("the secret has no name")
	}
	if _, again := s.held[about.Name]; !again && len(s.held) == wire.MaxCredentials {
		return refuse("there are too many")
	}
	run, err := json.Marshal(s.run)
	if err != nil {
		return refuse("the run has no name")
	}
	enc, err := base64.StdEncoding.DecodeString(m.Enc)
	if err != nil {
		return refuse("the key does not have its form")
	}
	text, err := base64.StdEncoding.DecodeString(m.Ciphertext)
	if err != nil {
		return refuse("the value does not have its form")
	}
	info := sealInfo + `{"run_id":` + string(run) + `,"secret":` + m.For + `}`
	value, err := hpke.Open(s.key, hpke.HKDFSHA384(), hpke.AES256GCM(), []byte(info), append(enc, text...))
	if err != nil {
		return answer, nil
	}
	if !isKey(value) {
		clear(value)
		return answer, nil
	}
	clear(s.held[about.Name].value)
	s.held[about.Name] = sealedValue{value: value, host: host, header: strings.ToLower(about.Use.Header), prefix: prefix}
	answer.Opened = true
	return answer, nil
}

// leastKey is the shortest key. The mask of the answers needs it: a shorter text is in every other page.
const leastKey = 8

// isKey holds a value to what the operator asks of a stored key: visible ASCII, without spaces and ends of lines.
func isKey(b []byte) bool {
	return len(b) >= leastKey && len(b) <= wire.MaxCredentialBytes && !slices.ContainsFunc(b, func(c byte) bool { return c < '!' || c > '~' })
}

// into adds the values to those of files, once the config frame is there. A slot must have the header and the text before
// the value that the client sealed it for. No value is taken after this, so the key goes.
func (s *sealed) into(given []wire.GivenCredential, values map[string][]byte) (map[string][]byte, error) {
	s.key = nil
	if len(s.held) == 0 {
		return values, nil
	}
	all := make(map[string][]byte, len(values)+len(s.held))
	for name, v := range values {
		all[name] = v
	}
	for name, v := range s.held {
		if _, double := all[name]; double {
			return values, fmt.Errorf("%w: a value for %q came sealed and in a file", ErrControlFrame, name)
		}
		for _, g := range given {
			if g.Slot == name && (g.Header != v.header || g.Prefix != v.prefix) {
				return values, fmt.Errorf("%w: the slot %q is not what its value was sealed for", ErrControlFrame, name)
			}
		}
		all[name] = v.value
	}
	return all, nil
}

// fits says whether the rules send each value to the host that it was sealed for, and to no other.
func (s *sealed) fits(st *state) error {
	for name, v := range s.held {
		if st.slotHost[name] != v.host {
			return fmt.Errorf("%w: the slot %q does not go to the host that its value was sealed for", ErrControlFrame, name)
		}
	}
	return nil
}

func (s *sealed) wipe() {
	s.key = nil
	for _, v := range s.held {
		clear(v.value)
	}
}
