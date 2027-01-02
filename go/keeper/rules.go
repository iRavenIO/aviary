package keeper

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/run"
)

// The network rules of a run that is going. A person changes them by changeSettings or by the answer to a question
// (questions.go), and never the program: both calls come from the core, which names the person.

// liveKeys are the settings that change in a running run. The place names them in live_settings.
var liveKeys = []string{keyAllow, keyDeny, keyMode}

const (
	// ruleWait is how long a helper may take to put new rules in force. After that it counts as lost.
	ruleWait = 20 * time.Second
	// mostChange is the longest text of a change, so that it fits into its record with everything around it.
	mostChange = 24 << 10
)

// rules are those of one run. Whoever changes them holds change from the look at the policy until they are in force.
type rules struct {
	k      *Keeper
	change chan struct{}

	mu      sync.Mutex // for what follows, and never held while something waits
	request run.Request
	force   run.Terms

	asks asks
}

func newRules(k *Keeper) *rules {
	r := &rules{k: k, change: make(chan struct{}, 1), request: k.cfg.Request}
	r.asks.init()
	return r
}

// began takes the terms that the run starts with.
func (r *rules) began(t run.Terms, q askRules) {
	r.mu.Lock()
	r.force = t
	r.mu.Unlock()
	r.asks.mu.Lock()
	r.asks.rules = q
	r.asks.mu.Unlock()
}

func (r *rules) hold(ctx context.Context) error {
	select {
	case r.change <- struct{}{}:
		return nil
	case <-ctx.Done():
		return &run.Error{Code: run.Unavailable, Message: "Another change of the rules is still on its way."}
	}
}

func (r *rules) release() { <-r.change }

// with gives the request and the terms of the run under other settings, or why they cannot be.
func (r *rules) with(change map[string]any) (run.Request, run.Terms, error) {
	r.mu.Lock()
	request := r.request
	r.mu.Unlock()
	set := maps.Clone(request.Settings)
	if set == nil {
		set = map[string]any{}
	}
	maps.Copy(set, change)
	request.Settings = set
	t, _, err := r.k.policy.fold(request, true)
	return request, t, err
}

// running refuses a change of a run that is not running. In a run that is cut off nothing passes, and nobody can be told
// what the change did.
func (r *rules) running() error {
	if now, _ := r.k.driver.Run(); now.State != run.Running {
		return wrongState(string(now.State), "The rules change only while the run is running.")
	}
	return nil
}

// settings carries out changeSettings: all of it, or nothing.
func (r *rules) settings(ctx context.Context, by run.Actor, change map[string]any) (map[string]any, error) {
	if len(change) == 0 {
		return nil, bad("The request names no setting.")
	}
	for key, v := range change {
		if !slices.Contains(liveKeys, key) {
			return nil, notHere(key, "the key does not change in a run that is going")
		}
		if v == nil {
			return nil, bad("A setting has no value.")
		}
	}
	if err := r.hold(ctx); err != nil {
		return nil, err
	}
	defer r.release()
	if err := r.running(); err != nil {
		return nil, err
	}
	names := slices.Sorted(maps.Keys(change))
	rec := run.Record{Kind: "system", Outcome: outcomeOK, Summary: "Network rules changed: " + strings.Join(names, ", "), Actor: &by,
		Attrs: map[string]any{"note": "control", "control": "settings", "value": strings.Join(names, ", ")}}
	request, terms, err := r.with(change)
	if err != nil {
		if e := (*run.Error)(nil); asRun(err, &e) && e.Code == run.PolicyRefused {
			rec.Outcome, rec.Summary = outcomeBlocked, "A policy refused new network rules: "+strings.Join(names, ", ")
			_ = r.k.store.Record(ctx, rec) // the refusal stands also without it
		}
		return nil, err
	}
	out := map[string]any{}
	for _, key := range names {
		out[key] = terms.Settings[key]
	}
	text, err := json.Marshal(out)
	if err != nil {
		return nil, err
	}
	if len(text) > mostChange {
		return nil, &run.Error{Code: run.TooLarge, Message: "The rules are too long for one change.", Details: map[string]any{"limit_bytes": mostChange}}
	}
	rec.Attrs["settings"] = json.RawMessage(text)
	if err := r.k.store.Record(ctx, rec); err != nil {
		return nil, errNotRecorded
	}
	return out, r.carry(ctx, request, terms)
}

// carry puts terms in force. The caller holds change, and the record is written.
func (r *rules) carry(ctx context.Context, request run.Request, t run.Terms) error {
	if err := r.k.gateway.setRules(ctx, t); err != nil {
		return &run.Error{Code: run.Unavailable, Message: "The gateway of the run did not take the rules, so the run ends."}
	}
	r.mu.Lock()
	r.request, r.force = request, t
	r.mu.Unlock()
	return nil
}

// allowed gives the settings that add one rule to those of the run.
func (r *rules) allowed(rule map[string]any) (map[string]any, error) {
	r.mu.Lock()
	list, set := r.request.Settings[keyAllow].([]any)
	force := r.force.Settings[keyAllow]
	r.mu.Unlock()
	if !set && force != nil { // the list of a policy's defaults holds, and a list of our own would take its place
		text, err := json.Marshal(force)
		if err != nil {
			return nil, err
		}
		if err := json.Unmarshal(text, &list); err != nil {
			return nil, err
		}
	}
	return map[string]any{keyAllow: append(slices.Clone(list), rule)}, nil
}

// remove takes the rule of an answer out again. Nobody asked for it now: the time of the answer is over.
func (r *rules) remove(ctx context.Context, id, host string) error {
	if err := r.hold(ctx); err != nil {
		return err
	}
	defer r.release()
	r.mu.Lock()
	list, _ := r.request.Settings[keyAllow].([]any)
	r.mu.Unlock()
	kept := slices.DeleteFunc(slices.Clone(list), func(e any) bool {
		rule, is := e.(map[string]any)
		return is && rule["id"] == id
	})
	if len(kept) == len(list) {
		return nil // somebody set another list since
	}
	if err := r.running(); err != nil {
		return err
	}
	request, terms, err := r.with(map[string]any{keyAllow: kept})
	if err != nil {
		return err
	}
	if err := r.k.store.Record(ctx, run.Record{Kind: "system", Outcome: outcomeOK, Summary: "Network rule removed, its time is over: " + host,
		Actor: &run.Actor{Kind: "system", VouchedBy: "cluster"}, Attrs: map[string]any{"note": "rule-removed", "ruleId": id, "host": host}}); err != nil {
		return err
	}
	return r.carry(ctx, request, terms)
}

// setRules gives the helpers the rules of t and returns when they are in force. The injector comes first, so that no request
// the proxy lets through meets one that does not know its rule; the proxy closes what may not stay open. What goes wrong
// ends the run, since nobody knows then which rules hold.
func (g *gateway) setRules(ctx context.Context, t run.Terms) error {
	start, err := startMessage(t)
	if err != nil {
		return err
	}
	markSecrets(g.secrets, start.Policy.Rules)
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), ruleWait)
	defer cancel()
	if err := g.hold(ctx); err != nil {
		g.fail(err)
		return err
	}
	defer g.release()
	g.mu.Lock()
	conns, closing, cut := g.conns, g.closing, g.cut
	g.mu.Unlock()
	if conns == nil || closing {
		return errors.New("keeper: the gateway is not open")
	}
	m := pod.SetRules{Mode: start.Mode, Rules: start.Policy.Rules, Deny: start.Policy.Deny}
	if cut { // the mode of the run comes back with the traffic
		m.Mode = pod.ModeBlocked
	}
	for _, h := range []struct {
		name string
		to   *pod.Conn
	}{{"injector", &conns.Injector}, {"proxy", &conns.Proxy}} {
		g.numbered++
		m.Number = g.numbered
		err := send(ctx, h.to.Control, m)
		if err == nil {
			select {
			case got := <-g.inForce:
				if got != (inForce{h.name, m.Number}) {
					err = fmt.Errorf("%w: %s answers about other rules", ErrHelper, got.helper)
				}
			case <-g.down:
				return g.why
			case <-ctx.Done():
				err = fmt.Errorf("%w: %s does not say that the new rules hold", ErrHelper, h.name)
			}
		}
		if err != nil {
			g.fail(err)
			return err
		}
	}
	// av-netstack only needs to know for which names it answers.
	if err := send(ctx, conns.Netstack.Control, pod.SetMode{Mode: m.Mode, AgentRules: []pod.Rule{}}); err != nil {
		g.fail(err)
		return err
	}
	g.mu.Lock()
	g.mode = start.Mode
	g.mu.Unlock()
	return nil
}

// inForce is what a helper says about a set-rules.
type inForce struct {
	helper string
	number uint64
}
