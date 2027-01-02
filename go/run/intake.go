package run

import (
	"context"
	"crypto/sha512"
	"hash"
	"slices"
	"sync"
)

// piece is one input that the client sends.
type piece struct {
	name     InputName
	bytes    int64
	digest   string
	received int64
	sum      hash.Hash
	done     bool
}

func (p *piece) status() InputStatus {
	state := "partial"
	switch {
	case p.done:
		state = "complete"
	case p.received == 0:
		state = "missing"
	}
	return InputStatus{Input: p.name, State: state, ReceivedBytes: p.received, Bytes: p.bytes}
}

// intake is what the client still has to send. Its fields belong to the driver's mutex.
type intake struct {
	// one is held during a call that writes an input or a secret, so that two never mix.
	one     sync.Mutex
	pieces  []*piece
	secrets []SecretStatus
}

func newIntake(r Request) *intake {
	in := &intake{}
	add := func(name InputName, bytes int64, digest string) {
		in.pieces = append(in.pieces, &piece{name: name, bytes: bytes, digest: digest, sum: sha512.New384()})
	}
	if r.Inputs != nil {
		if f := r.Inputs.Files; f != nil && f.Kind == KindArchive {
			add(InputFiles, f.Bytes, f.Digest)
		}
		if t := r.Inputs.Prompt; t != nil {
			add(InputPrompt, t.Bytes, t.Digest)
		}
		if t := r.Inputs.Environment; t != nil {
			add(InputEnvironment, t.Bytes, t.Digest)
		}
	}
	for _, s := range r.Secrets {
		if s.OnMac {
			continue // the run waits for no value
		}
		state := "missing"
		if s.Source != nil { // drivable let it pass, so the keeper has the value
			state = "held"
		}
		in.secrets = append(in.secrets, SecretStatus{Name: s.Name, State: state})
	}
	return in
}

func (in *intake) complete() bool {
	return !slices.ContainsFunc(in.pieces, func(p *piece) bool { return !p.done }) &&
		!slices.ContainsFunc(in.secrets, func(s SecretStatus) bool { return s.State != "held" })
}

func (in *intake) waitingFor(until Time) *WaitingFor {
	w := &WaitingFor{Inputs: []InputStatus{}, Secrets: slices.Clone(in.secrets), Until: until}
	if w.Secrets == nil {
		w.Secrets = []SecretStatus{}
	}
	for _, p := range in.pieces {
		w.Inputs = append(w.Inputs, p.status())
	}
	return w
}

func (d *Driver) pieceLocked(name InputName) (*piece, error) {
	i := slices.IndexFunc(d.in.pieces, func(p *piece) bool { return p.name == name })
	if i < 0 {
		return nil, refuse(NotFound, nil, "The run declares no such input.")
	}
	if err := d.needLocked(Waiting); err != nil {
		return nil, err
	}
	return d.in.pieces[i], nil
}

// Input says how much of an input has arrived.
func (d *Driver) Input(name InputName) (InputStatus, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	p, err := d.pieceLocked(name)
	if err != nil {
		return InputStatus{}, err
	}
	return p.status(), nil
}

// PutInput takes one part of an input. The run goes on by itself when the last piece is there.
func (d *Driver) PutInput(ctx context.Context, name InputName, position int64, b []byte) (InputStatus, error) {
	d.in.one.Lock()
	defer d.in.one.Unlock()
	d.mu.Lock()
	p, err := d.pieceLocked(name)
	if err != nil {
		d.mu.Unlock()
		return InputStatus{}, err
	}
	was := *p
	d.mu.Unlock()
	n := int64(len(b))
	switch {
	case was.done && position+n == was.bytes:
		// The client did not see the answer to its last part. Nothing changes: the digest was right.
		return was.status(), nil
	case was.done:
		return InputStatus{}, refuse(WrongPosition, map[string]any{"received_bytes": was.received}, "The input is complete.")
	case position != was.received:
		return InputStatus{}, refuse(WrongPosition, map[string]any{"received_bytes": was.received}, "The part does not begin where the last one ended.")
	case n > d.cfg.Limits.PartBytes:
		return InputStatus{}, refuse(TooLarge, map[string]any{"limit_bytes": d.cfg.Limits.PartBytes}, "The part is too large.")
	case n > was.bytes-was.received:
		return InputStatus{}, refuse(TooLarge, map[string]any{"limit_bytes": was.bytes}, "The input is larger than the run declares.")
	case n == 0:
		return InputStatus{}, badMember("", "the part is empty")
	}
	if err := d.cfg.Store.WriteInput(ctx, name, position, b); err != nil {
		return InputStatus{}, refuse(Unavailable, nil, "The part could not be stored.")
	}

	d.mu.Lock()
	defer d.mu.Unlock()
	// The run can have ended or been stopped meanwhile.
	if err := d.needLocked(Waiting); err != nil {
		return InputStatus{}, err
	}
	p.sum.Write(b)
	p.received += n
	if p.received == p.bytes {
		if digestText(p.sum.Sum(nil)) != p.digest {
			p.received = 0
			p.sum.Reset()
			d.refreshLocked()
			return InputStatus{}, refuse(DigestMismatch, nil, "The bytes do not have the declared digest. The input begins again.")
		}
		p.done = true
	}
	d.refreshLocked()
	return p.status(), nil
}

// PutSecret gives a sealed secret to the injector. A second call replaces the value.
func (d *Driver) PutSecret(ctx context.Context, name string, s SealedSecret) (SecretStatus, error) {
	d.in.one.Lock()
	defer d.in.one.Unlock()
	at := slices.IndexFunc(d.in.secrets, func(x SecretStatus) bool { return x.Name == name })
	if at < 0 {
		return SecretStatus{}, refuse(NotFound, nil, "The run names no such secret.")
	}
	d.mu.Lock()
	err := d.needLocked(Waiting)
	d.mu.Unlock()
	if err != nil {
		return SecretStatus{}, err
	}
	if err := d.cfg.Gateway.Secret(ctx, name, s); err != nil {
		return SecretStatus{}, err
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.needLocked(Waiting); err != nil {
		return SecretStatus{}, err
	}
	d.in.secrets[at].State = "held"
	d.refreshLocked()
	return d.in.secrets[at], nil
}

// refreshLocked shows what is still missing.
func (d *Driver) refreshLocked() {
	if d.run.WaitingFor != nil {
		d.run.WaitingFor = d.in.waitingFor(d.run.WaitingFor.Until)
	}
	d.changedLocked()
}
