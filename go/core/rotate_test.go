package core

import "testing"

func TestNewSealKeysThatSomebodyNames(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.beats(5)
	before := c.Identity().Fingerprint()
	must(0, c.Close())
	p.options.Keys = must(MakeFileKeys(t.TempDir()))
	p.options.NewSealKeys = before
	if _, err := Open(t.Context(), p.options); err == nil {
		t.Fatal("the name of the old keys let new ones in")
	}
	p.options.NewSealKeys = must(FingerprintOf(p.options.Keys))
	c = p.open()
	if c.Identity().Fingerprint() != p.options.NewSealKeys {
		t.Error("it has other keys")
	}
	k = p.keeper(c, runB, 1, spool2)
	k.send(start())
	k.beats(5)
	for _, run := range []string{runA, runB} {
		v, err := c.Check(t.Context(), run)
		if err != nil {
			t.Error(err)
		}
		for _, fault := range v.Faults {
			// The clock of the test went on for the other run.
			if fault.Kind != "heartbeat-gap" {
				t.Errorf("%s: %+v", run, fault)
			}
		}
	}
	must(0, c.Close())
	// From now on they are the keys of the volume.
	p.options.NewSealKeys = ""
	_ = p.open().Close()
}
