package core

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

// Somebody puts another pair of valid seal keys into the Secret.
func TestOtherSealKeysAreNotTaken(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.beats(5)
	before := c.Identity().Fingerprint()
	must(0, c.Close())
	mine := p.options.Keys
	p.options.Keys = must(MakeFileKeys(t.TempDir()))
	if other, err := Open(t.Context(), p.options); err == nil {
		t.Error("other seal keys were taken without a word")
		_ = other.Close()
	} else if !strings.Contains(err.Error(), before) {
		t.Error("the error does not name the keys of the volume:", err)
	}
	p.options.Keys = mine
	_ = p.open().Close()
}

// Somebody who may write the mark, and does not have the key of the store, makes one that fits a volume of his own.
func TestAForgedMark(t *testing.T) {
	p := newPlace(t)
	c := p.open()
	k := p.keeper(c, runA, 1, spool1)
	k.send(start())
	k.beats(5)
	must(0, c.marker.write(t.Context()))
	must(0, c.Close())
	path := string(p.options.Marks.(FileMarks))
	good := must(os.ReadFile(path))
	value := must(record.Parse(good, maxMarkText))
	without := func(names ...string) []byte {
		var kept []record.Member
		for _, m := range value.Members() {
			if !strings.Contains(strings.Join(names, " "), m.Name) {
				kept = append(kept, m)
			}
		}
		if len(names) > 1 {
			kept = append(kept, record.Field("runs", record.ObjectValue()))
		}
		return must(record.ObjectValue(kept...).Canonical())
	}
	for name, forged := range map[string][]byte{
		"a changed number": bytes.Replace(good, []byte(`"seq":`), []byte(`"seq":9`), 1),
		"a run taken out":  without("runs", " "),
		"no MAC":           without("mac"),
		"another member":   bytes.Replace(good, []byte(`{"boot"`), []byte(`{"also":1,"boot"`), 1),
	} {
		if bytes.Equal(forged, good) {
			t.Fatal(name)
		}
		must(0, os.WriteFile(path, forged, 0o600))
		if c, err := Open(t.Context(), p.options); err == nil {
			t.Errorf("%s: the mark was taken", name)
			_ = c.Close()
		}
	}
	must(0, os.WriteFile(path, good, 0o600))
	if again := p.open(); again.sender != c.sender {
		t.Error("the true mark was not taken")
	}
}

func TestAMarkOfAnotherCore(t *testing.T) {
	p, other := newPlace(t), newPlace(t)
	_ = p.open().Close()
	p.options.Dir = filepath.Join(t.TempDir(), "volume")
	p.options.StoreKey = other.options.StoreKey
	if c, err := Open(t.Context(), p.options); err == nil {
		t.Error("an empty volume took a mark that was made with another key of the store")
		_ = c.Close()
	}
}
