package run

import (
	"bytes"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"math/big"
	"slices"
	"strconv"
	"strings"
)

// MaxRequestBytes is the largest body of createRun.
const MaxRequestBytes = 1_310_720

// DigestOf returns the digest of b in the form of the contract.
func DigestOf(b []byte) string {
	s := sha512.Sum384(b)
	return digestText(s[:])
}

func digestText(sum []byte) string { return "sha384:" + hex.EncodeToString(sum) }

// ParseRequest reads the body of createRun and holds it against the contract. The digest is over its
// canonical form, so two bodies that differ in the order of members or in spaces have the same one.
func ParseRequest(body []byte) (Request, string, error) {
	var r Request
	if len(body) > MaxRequestBytes {
		return r, "", refuse(TooLarge, map[string]any{"limit_bytes": MaxRequestBytes}, "The request is too large.")
	}
	c, err := decode("RunRequest", body, &r)
	if err != nil {
		return Request{}, "", err
	}
	if r.Policy != nil && DigestOf([]byte(r.Policy.Document)) != r.Policy.SHA384 {
		return Request{}, "", refuse(DigestMismatch, map[string]any{"member": "policy"}, "The policy does not have the declared digest.")
	}
	return r, DigestOf(c), nil
}

// ParsePrompt reads the content of the input prompt.
func ParsePrompt(body []byte) (PromptInput, error) {
	var p PromptInput
	_, err := decode("PromptInput", body, &p)
	return p, err
}

// ParseEnvironment reads the content of the input environment.
func ParseEnvironment(body []byte) (EnvironmentInput, error) {
	var e EnvironmentInput
	_, err := decode("EnvironmentInput", body, &e)
	return e, err
}

// maxArguments is the most bytes of all arguments of an exec together.
const maxArguments = 128 << 10

// ParseExec reads the body of createExec.
func ParseExec(body []byte) (ExecRequest, error) {
	var e ExecRequest
	if _, err := decode("ExecRequest", body, &e); err != nil {
		return e, err
	}
	n := 0
	for _, a := range e.Argv {
		n += len(a)
	}
	if n > maxArguments {
		return e, badMember("argv", "all arguments together are too long")
	}
	return e, nil
}

// ParseActor reads the caller of a call, whom somebody else has checked.
func ParseActor(text []byte) (Actor, error) {
	var a Actor
	_, err := decode("Actor", text, &a)
	return a, err
}

// decode reads body strictly, holds it against the schema called name and puts it into out. It
// returns the canonical form.
func decode(name string, body []byte, out any) ([]byte, error) {
	v, err := parseStrict(body)
	if err != nil {
		return nil, badMember("", err.Error())
	}
	if bad := validate(name, v); bad != nil {
		return nil, badMember(bad.member, bad.why)
	}
	c := canonical(v)
	dec := json.NewDecoder(bytes.NewReader(c))
	dec.UseNumber() // a setting keeps its number as it was written
	if err := dec.Decode(out); err != nil {
		return nil, badMember("", "a value does not fit its type")
	}
	return c, nil
}

// CheckOffer refuses by name what a place does not offer. A wish is never dropped in silence.
func CheckOffer(r Request, p Place) error {
	feature := func(member, name string) error {
		if o := p.Features[name]; !o.Offered {
			why := o.Reason
			if why == "" {
				why = "The place does not say that it has this."
			}
			return notOffered(member, why)
		}
		return nil
	}
	// The contract has these three and no code does them, whatever the place says.
	switch {
	case r.Notify != nil:
		return notOffered("notify", "This version sends no notice. Follow the events.")
	case r.NetworkRules != nil:
		return notOffered("network_rules", "Use the keys run.network.* in settings.")
	case r.Results != nil && r.Results.Push != nil:
		return notOffered("results.push", "This version pushes no branch. Take the patch.")
	}
	if r.Line != nil {
		if err := feature("line", "line"); err != nil {
			return err
		}
	}
	if r.Resumes != "" {
		if err := feature("resumes", "resume"); err != nil {
			return err
		}
	}
	if r.Inputs != nil && r.Inputs.Files != nil && r.Inputs.Files.Kind == KindGit {
		if err := feature("inputs.files", "clone"); err != nil {
			return err
		}
	}
	if r.Program.Kind == KindAgent && !slices.Contains(p.Agents, r.Program.Agent) {
		return notOffered("program.agent", "The place does not have this agent.")
	}
	if !slices.Contains(p.Lives, r.Life) {
		return notOffered("life", "The place does not have this life.")
	}
	if !slices.Contains(p.Interactions, r.Interaction) {
		return notOffered("interaction", "The place does not have this interaction.")
	}
	if _, err := LevelOf(r, p); err != nil {
		return err
	}
	if r.Image != "" && !slices.ContainsFunc(p.Images, func(i PlaceImage) bool { return i.Name == r.Image }) {
		return notOffered("image", "The place does not have this image.")
	}
	if err := checkInputs(r.Inputs, p.Limits); err != nil {
		return err
	}
	return checkSettings(r, p)
}

// LevelOf returns the level of a run: the one it names, or the place's own. Nothing falls back to a
// lower one.
func LevelOf(r Request, p Place) (string, error) {
	level := r.Level
	if level == "" {
		if p.DefaultLevel == nil {
			return "", notOffered("level", "The place has no level of its own choice. Name one.")
		}
		level = *p.DefaultLevel
	}
	if !slices.Contains(p.Levels, level) {
		return "", notOffered("level", "The place does not have this level.")
	}
	return level, nil
}

// The most bytes of the inputs that are text. The contract fixes them for every place.
const (
	MaxPromptBytes      = 1 << 20
	MaxEnvironmentBytes = 256 << 10
)

func checkInputs(in *Inputs, l PlaceLimits) error {
	if in == nil {
		return nil
	}
	over := func(member string, n, limit int64) error {
		if n <= limit {
			return nil
		}
		return refuse(TooLarge, map[string]any{"member": member, "limit_bytes": limit}, "The input is too large.")
	}
	if in.Files != nil {
		if err := over("inputs.files", in.Files.Bytes, l.ArchiveBytes); err != nil {
			return err
		}
	}
	if in.Prompt != nil {
		if err := over("inputs.prompt", in.Prompt.Bytes, MaxPromptBytes); err != nil {
			return err
		}
	}
	if in.Environment != nil {
		return over("inputs.environment", in.Environment.Bytes, MaxEnvironmentBytes)
	}
	return nil
}

// checkSettings looks at the keys whose limits the place names. All others are the policy's to check.
func checkSettings(r Request, p Place) error {
	for _, key := range slices.Sorted(mapKeys(r.Settings)) {
		v, member := r.Settings[key], "settings."+key
		switch {
		case r.Program.Kind == KindCommand && strings.HasPrefix(key, "run.agent."):
			return notOffered("settings", "A command has no settings of an agent.")
		case key == "run.vm.cpus":
			n, ok := wholeNumber(v)
			if !ok || n < 1 {
				return badMember(member, "it is not a number of processors")
			}
			if n > int64(p.Sizes.MaxCPUs) {
				return notOffered(member, "The place does not give a run that many processors.")
			}
		case key == "run.vm.memory":
			t, _ := v.(string)
			want, ok := memoryBytes(t)
			if !ok {
				return badMember(member, "it is not a size of memory")
			}
			// A place whose own limit cannot be read gives none.
			if most, ok := memoryBytes(p.Sizes.MaxMemory); !ok || want.Cmp(most) > 0 {
				return notOffered(member, "The place does not give a run that much memory.")
			}
		}
	}
	return nil
}

func mapKeys(m map[string]any) func(func(string) bool) {
	return func(yield func(string) bool) {
		for k := range m {
			if !yield(k) {
				return
			}
		}
	}
}

func wholeNumber(v any) (int64, bool) {
	n, ok := v.(json.Number)
	if !ok {
		return 0, false
	}
	i, err := strconv.ParseInt(string(n), 10, 64)
	return i, err == nil
}

// memoryBytes reads a size such as "8 GB". A long row of digits is a large number, not an overflow.
func memoryBytes(s string) (*big.Int, bool) {
	if len(s) > 32 || !matches(`^[0-9]+ ?(MB|GB)$`, s) {
		return nil, false
	}
	unit := int64(1 << 20)
	if strings.HasSuffix(s, "GB") {
		unit = 1 << 30
	}
	n, ok := new(big.Int).SetString(strings.TrimSpace(s[:len(s)-2]), 10)
	if !ok || n.Sign() == 0 {
		return nil, false
	}
	return n.Mul(n, big.NewInt(unit)), true
}
