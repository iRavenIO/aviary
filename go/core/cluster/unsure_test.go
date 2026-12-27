package cluster

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
)

// hanging is a place whose server takes the question and gives no answer.
type hanging struct {
	*place
	gate chan struct{}
}

func (h hanging) Read(ctx context.Context) (Raw, error) {
	select {
	case <-h.gate:
	case <-ctx.Done():
		return Raw{}, ctx.Err()
	}
	return h.place.Read(ctx)
}

func TestAServerThatHangsHoldsNobody(t *testing.T) {
	_, known := newKey()
	_, late := newKey()
	h, now := hanging{&place{raw: rawOf(runOf(runA, "u1", known))}, make(chan struct{}, 1)}, noon
	d := NewDirectory(h, func() time.Time { return now }, nil)
	h.gate <- struct{}{}
	if err := d.Refresh(t.Context()); err != nil {
		t.Fatal(err)
	}
	now = now.Add(fresh + time.Second)
	h.raw = rawOf(runOf(runA, "u1", known), runOf(runB, "u2", late))
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	for i := range 200 {
		if from, there, err := d.Keeper(ctx, known); err != nil || !there || from.Run != runA {
			t.Fatal("a keeper of the last picture waits for the server:", i, there, err)
		}
	}
	// One that came since is not told that another keeper has its place.
	if _, there, err := d.Keeper(ctx, late); there || !errors.Is(err, ErrUnknown) || ctx.Err() != nil {
		t.Error(there, err, ctx.Err())
	}
	now = now.Add(stale)
	if _, there, err := d.Keeper(ctx, known); there || !errors.Is(err, ErrUnknown) || ctx.Err() != nil {
		t.Error("an old picture lets somebody in", there, err, ctx.Err())
	}
	h.gate <- struct{}{}
	if err := d.Refresh(ctx); err != nil {
		t.Fatal(err)
	}
	// That read began long ago, so the picture is as old. The next one is new.
	h.gate <- struct{}{}
	if err := d.Refresh(ctx); err != nil {
		t.Fatal(err)
	}
	if _, there, err := d.Keeper(ctx, late); !there || err != nil {
		t.Error("the answer came, and nobody hears of it", err)
	}
}

func TestNobodyIsGoneBecauseItCannotBeRead(t *testing.T) {
	_, first := newKey()
	_, second := newKey()
	_, third := newKey()
	key, pin := newKey()
	odd := runOf(runA, "u1", first)
	odd["keeper"] = "two"
	unclear := runOf(runA, "u1", first[:40])
	for name, c := range map[string]struct {
		raw Raw
		run string
	}{
		"a run.json with another type":   {rawOf(odd, runOf(runB, "u3", third)), runA},
		"a keeper with half a pin":       {rawOf(unclear, runOf(runB, "u3", third)), ""},
		"two runs with one id":           {rawOf(runOf(runA, "u1", first), runOf(runA, "u2", second), runOf(runB, "u3", third)), runA},
		"two runs with one keeper's key": {rawOf(runOf(runA, "u1", first), runOf(runC, "u2", first), runOf(runB, "u3", third)), ""},
	} {
		c.raw.Accesses = [][]byte{ended(key, nil, object{"endedRun": runA})}
		d, _, _ := directory(c.raw)
		if _, there, err := d.Keeper(t.Context(), first); there || !errors.Is(err, ErrUnknown) {
			t.Errorf("%s: its keeper hears that it lost its place: %v %v", name, there, err)
		}
		// Whoever stands there without any doubt goes on.
		if from, there, err := d.Keeper(t.Context(), third); !there || err != nil || from.Run != runB {
			t.Errorf("%s: another keeper: %v %v", name, there, err)
		}
		if c.run == "" {
			continue
		}
		if _, err := d.Origin(t.Context(), c.run); !intake.IsCode(err, intake.CodeUnavailable) {
			t.Errorf("%s: %v", name, err)
		}
		// The run may live, so an access to its records after its end counts for nothing yet.
		if found, err := d.Accesses(t.Context(), pin); len(found) != 0 || !errors.Is(err, ErrUnknown) {
			t.Errorf("%s: %+v %v", name, found, err)
		}
	}
}

func TestAccessesAndNamesThatDoNotFit(t *testing.T) {
	key, pin := newKey()
	early := rawOf()
	early.Accesses = [][]byte{ended(key, object{"creationTimestamp": at(-61)}, object{"validMinutes": 120})}
	d, _, _ := directory(early)
	if found, err := d.Accesses(t.Context(), pin); len(found) != 0 || err != nil {
		t.Errorf("an access from before the place was trusted counts: %+v %v", found, err)
	}
	// A ConfigMap that says it is the one of another run.
	_, keeper := newKey()
	raw := rawOf(runOf(runA, "u1", keeper))
	raw.Maps[mapRun+"u2"] = raw.Maps[mapRun+"u1"]
	delete(raw.Maps, mapRun+"u1")
	d, _, _ = directory(raw)
	if _, there, err := d.Keeper(t.Context(), keeper); there || !errors.Is(err, ErrUnknown) {
		t.Error(there, err)
	}
}

func TestTheListOfRunsNamesWhatItCannotTell(t *testing.T) {
	_, first := newKey()
	odd := runOf(runC, "u3", first)
	odd["keeper"] = "two"
	d, _, _ := directory(rawOf(runOf(runA, "u1", first), runOf(runB, "u2", ""), runOf(runB, "u4", "")))
	l := must(d.Runs(t.Context()))
	if len(l.Runs) != 1 || len(l.Twice) != 1 || l.Twice[0] != runB || l.Gone(runA) || l.Gone(runB) || !l.Gone(runC) {
		t.Errorf("%+v", l)
	}
	d, _, _ = directory(rawOf(runOf(runA, "u1", first), odd))
	if l = must(d.Runs(t.Context())); len(l.Unread) != 1 || l.Unread[0] != "run-u3" || l.Gone(runC) {
		t.Errorf("%+v", l)
	}
}

// The key of a keeper is public, so anybody can put it into an access of his own.
func TestAnAccessTakesNoKeeperAway(t *testing.T) {
	public, pin := newKey()
	raw := rawOf(runOf(runA, "u1", pin), runOf(runB, "u2", ""), runOf(runB, "u3", ""))
	raw.Accesses = [][]byte{ended(public, nil, object{"endedRun": runB})}
	d, _, _ := directory(raw)
	if from, there, err := d.Keeper(t.Context(), pin); !there || err != nil || from.Run != runA {
		t.Error(there, err)
	}
}

type fixed struct {
	Source
	raw Raw
}

func (f fixed) Read(context.Context) (Raw, error) { return f.raw, nil }

// Without the ConfigMap that says since when the place is trusted, a list says nothing about what it leaves out.
func TestNobodyIsGoneFromAPlaceThatDoesNotSayWhatItIs(t *testing.T) {
	for name, place := range map[string]map[string]string{"no place": nil, "no time": {}, "no known time": {memberSince: "today"}} {
		raw := Raw{Maps: map[string]map[string]string{}}
		if place != nil {
			raw.Maps[mapPlace] = place
		}
		p, _ := pictureOf(raw)
		if !p.since.IsZero() {
			t.Error(name, "is trusted")
		}
		d := NewDirectory(fixed{raw: raw}, nil, nil)
		if l, err := d.Runs(t.Context()); err != nil || l.Gone(runA) {
			t.Error(name, err)
		}
		// The keeper of a run that lives would end it when it heard that another one took over.
		if _, there, err := d.Keeper(t.Context(), "sha384:"+strings.Repeat("ab", 48)); there || err == nil {
			t.Error(name, "a key that nobody lists is told as one of nobody", err)
		}
	}
}
