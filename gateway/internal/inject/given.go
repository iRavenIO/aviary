package inject

import (
	"fmt"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// joinGiven makes the credentials of the given slots from their values. Each
// slot has one value, but for one whose value is on the Mac, and each value one slot: anything else is a fault of the
// one who laid out the pod, and no program starts on it. A value gets the
// checks of a secret of the frame. An error names the slot, never a value,
// and no name of a value that no slot has.
func joinGiven(given []wire.GivenCredential, values map[string][]byte) ([]wire.Credential, error) {
	out := make([]wire.Credential, 0, len(given))
	onMac := 0
	for _, g := range given {
		v, ok := values[g.Slot]
		if g.OnMac {
			if ok {
				return nil, fmt.Errorf("%w: a value for the slot %q, whose value is on the Mac", ErrControlFrame, g.Slot)
			}
			out = append(out, wire.Credential{Slot: g.Slot, Kind: wire.CredentialHeader, Header: g.Header, Prefix: g.Prefix, Placeholder: g.Placeholder})
			onMac++
			continue
		}
		if !ok {
			return nil, fmt.Errorf("%w: no value for the given slot %q", ErrControlFrame, g.Slot)
		}
		c := wire.Credential{Slot: g.Slot, Kind: wire.CredentialHeader, Header: g.Header, Prefix: g.Prefix,
			Placeholder: g.Placeholder, Secret: wire.NewSecret(v)}
		if err := (wire.InjectorConfig{Credentials: []wire.Credential{c}}).Validate(); err != nil {
			c.Secret.Wipe()
			return nil, fmt.Errorf("%w: the value of the given slot %q: %w", ErrControlFrame, g.Slot, err)
		}
		out = append(out, c)
	}
	// The wire gives no two slots one name, so this counts values without a slot.
	if len(values)+onMac != len(given) {
		return nil, fmt.Errorf("%w: a value that no given slot names", ErrControlFrame)
	}
	return out, nil
}
