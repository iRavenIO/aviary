package keeper

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// The keys that a client seals to the injector of this run (docs/adr/0022). The keeper carries the public half out and the
// sealed bytes in, and can open none of them.

const (
	// sealWait is how long the injector may take for one answer. One that is late could be taken for the next, so after it
	// the injector counts as lost.
	sealWait = 20 * time.Second
	// statementMargin is how long a statement holds longer than the run waits at most.
	statementMargin = time.Minute
	mostStatement   = 1 << 16
)

// shapeOf refuses a secret that the gateway cannot carry out, and gives the text before its value.
func shapeOf(s run.SecretRequest) (prefix string, err error) {
	after, found := "", true
	if s.Use.Format != "" {
		prefix, after, found = strings.Cut(s.Use.Format, "{secret}")
	}
	switch {
	case s.Use.Slot != "" || s.Use.Choice != "":
		return "", refused("secrets", "A secret names a host and a header here, not a slot.")
	case len(s.Use.Hosts) != 1:
		return "", refused("secrets", "A secret has one host.")
	case !found || after != "":
		return "", refused("secrets", "A format has text before {secret} only.")
	case s.Use.Variable == "":
		return "", refused("secrets", "A secret names the variable that gets its placeholder.")
	}
	return prefix, nil
}

// boundTo is what a client seals a value to, beside the run: the secret as its request has it, in canonical JSON.
func boundTo(s run.SecretRequest) (string, error) {
	text, err := json.Marshal(s)
	if err != nil {
		return "", err
	}
	value, err := record.ParsePlain(text, pod.MaxSealedForBytes)
	if err != nil {
		return "", err
	}
	canonical, err := value.Canonical()
	return string(canonical), err
}

func toInjector[T pod.Message](ctx context.Context, g *gateway, m pod.Message, answers <-chan T) (T, error) {
	return ask(ctx, g, "injector", func(c *pod.Conns) net.Conn { return c.Injector.Control }, m, answers)
}

// ask sends one message to a helper and waits for its answer. The caller who goes away does not end it.
func ask[T pod.Message](ctx context.Context, g *gateway, name string, to func(*pod.Conns) net.Conn, m pod.Message, answers <-chan T) (none T, err error) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), sealWait)
	defer cancel()
	g.mu.Lock()
	conns, closing := g.conns, g.closing
	g.mu.Unlock()
	if conns == nil || closing {
		return none, errors.New("keeper: the gateway is not open")
	}
	if err := send(ctx, to(conns), m); err != nil {
		g.fail(err)
		return none, err
	}
	select {
	case got := <-answers:
		return got, nil
	case <-g.down:
		return none, g.why
	case <-ctx.Done():
		err := fmt.Errorf("%w: %s does not answer about a key", ErrHelper, name)
		g.fail(err)
		return none, err
	}
}

var errNotWaiting = &run.Error{Code: run.WrongState, Message: "The run does not wait for secrets any more."}

// sealingKey gives the public key that the injector made. It is made at the first call.
func (g *gateway) sealingKey(ctx context.Context) ([]byte, error) {
	if err := g.hold(ctx); err != nil {
		return nil, err
	}
	defer g.release()
	if g.sealed.over {
		return nil, errNotWaiting
	}
	if g.sealed.public == nil {
		got, err := toInjector(ctx, g, pod.MakeSealingKey{}, g.sealed.keys)
		if err != nil {
			return nil, err
		}
		if g.sealed.public, err = base64.StdEncoding.DecodeString(got.Public); err != nil {
			return nil, err
		}
	}
	return g.sealed.public, nil
}

// Secret implements run.Gateway.
func (g *gateway) Secret(ctx context.Context, name string, s run.SealedSecret) error {
	no := &run.Error{Code: run.SecretUnreadable, Message: "The value does not open for this run and this secret."}
	at := slices.IndexFunc(g.secrets, func(x run.SecretRequest) bool { return x.Name == name })
	if at < 0 || g.secrets[at].Source != nil || g.secrets[at].OnMac {
		return &run.Error{Code: run.NotFound, Message: "The run waits for no value of this name."}
	}
	about, err := boundTo(g.asked[at])
	if err != nil {
		return err
	}
	m := pod.SealedSecret{For: about, Enc: s.Enc, Ciphertext: s.Ciphertext}
	if m.Validate() != nil {
		return no
	}
	if err := g.hold(ctx); err != nil {
		return err
	}
	defer g.release()
	switch {
	case g.sealed.over:
		return errNotWaiting
	case g.sealed.public == nil: // nobody has the key, so this was sealed to another one
		return no
	}
	got, err := toInjector(ctx, g, m, g.sealed.opened)
	switch {
	case err != nil:
		return err
	case got.Slot != name:
		err := fmt.Errorf("%w: injector answers about another secret", ErrHelper)
		g.fail(err)
		return err
	case !got.Opened:
		return no
	}
	return nil
}

// sealingKey is what a client gets: the key of the injector while the run waits for secrets, and the one of av-line when the run
// has a line, in a statement that the core signed.
func (k *Keeper) sealingKey(ctx context.Context) (run.SealingKey, error) {
	r, _ := k.driver.Run()
	line := k.gateway.line.asked != nil && !r.State.Ended() && r.State != run.Preparing
	// An injector that nobody sends a value to has no such key, and the question would end it.
	values := r.State == run.Waiting && slices.ContainsFunc(k.gateway.secrets, func(s run.SecretRequest) bool { return s.Source == nil && !s.OnMac })
	if !values && !line {
		return run.SealingKey{}, wrongState(string(r.State), "The run does not wait for secrets.")
	}
	var keys []runkey.Key
	if values {
		public, err := k.gateway.sealingKey(ctx)
		if err != nil && (!line || !errors.Is(err, errNotWaiting)) {
			return run.SealingKey{}, err
		}
		if err == nil {
			keys = append(keys, runkey.Key{Use: runkey.UseSecret, Alg: runkey.AlgSecret, Public: public})
		}
	}
	if line {
		public, err := k.gateway.lineKey(ctx)
		if err != nil {
			return run.SealingKey{}, err
		}
		keys = append(keys, runkey.Key{Use: runkey.UseLine, Alg: runkey.AlgSession, Public: public})
	}
	signed, err := k.cfg.Core.SignKeys(ctx, intake.KeyRequest{Seconds: int64((k.cfg.Limits.Supply + statementMargin) / time.Second),
		Keys: keys})
	if err != nil {
		return run.SealingKey{}, err
	}
	return halves(signed)
}

// halves parts a signed object into its statement and its signatures. The signatures are over the statement alone.
func halves(signed []byte) (run.SealingKey, error) {
	whole, err := record.Parse(signed, mostStatement)
	if err != nil {
		return run.SealingKey{}, err
	}
	statement, err := record.ObjectValue(slices.DeleteFunc(slices.Clone(whole.Members()), func(m record.Member) bool { return m.Name == "signatures" })...).Canonical()
	if err != nil {
		return run.SealingKey{}, err
	}
	var form struct {
		Signatures []struct {
			Alg   string `json:"alg"`
			KeyID string `json:"key_id"`
			Sig   string `json:"sig"`
		} `json:"signatures"`
	}
	if err := json.Unmarshal(signed, &form); err != nil {
		return run.SealingKey{}, err
	}
	out := run.SealingKey{Statement: base64.StdEncoding.EncodeToString(statement)}
	for _, s := range form.Signatures {
		out.Signatures = append(out.Signatures, run.SealingSignature{Alg: strings.ToUpper(s.Alg), KeyID: s.KeyID, Signature: s.Sig})
	}
	return out, nil
}
