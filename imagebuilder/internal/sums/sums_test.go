package sums

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

const (
	hashA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	hashB = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
)

var sample = hashA + " *fixture-server-cloudimg-arm64.img\n" +
	hashB + "  fixture-server-cloudimg-arm64.manifest\n"

func TestParseSample(t *testing.T) {
	entries, err := Parse([]byte(sample))
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("got %d entries, want 2", len(entries))
	}
	if entries[0].Name != "fixture-server-cloudimg-arm64.img" || !entries[0].Binary {
		t.Errorf("entry 0: %+v", entries[0])
	}
	if entries[1].Name != "fixture-server-cloudimg-arm64.manifest" || entries[1].Binary {
		t.Errorf("entry 1: %+v", entries[1])
	}
	d, err := Find(entries, "fixture-server-cloudimg-arm64.img")
	if err != nil {
		t.Fatal(err)
	}
	if d.String() != hashA {
		t.Errorf("found %s, want %s", d, hashA)
	}
	if _, err := Find(entries, "other.img"); !errors.Is(err, ErrNotFound) {
		t.Errorf("missing name: got %v, want ErrNotFound", err)
	}
	if _, err := Find(entries, "fixture-server-cloudimg-arm64"); !errors.Is(err, ErrNotFound) {
		t.Errorf("prefix of a name: got %v, want ErrNotFound", err)
	}
}

func TestParseAcceptsUppercaseAndNoFinalNewline(t *testing.T) {
	entries, err := Parse([]byte(strings.ToUpper(hashA) + " *a.img"))
	if err != nil {
		t.Fatal(err)
	}
	if entries[0].Digest.String() != hashA {
		t.Errorf("got %s", entries[0].Digest)
	}
}

func TestParseRefuses(t *testing.T) {
	for name, in := range map[string]string{
		"short digest":   hashA[:63] + " *a.img\n",
		"not hex":        "g" + hashA[1:] + " *a.img\n",
		"no space":       hashA + "**a.img\n",
		"bad mode":       hashA + " +a.img\n",
		"empty name":     hashA + " *\n",
		"tab separator":  hashA + "\t*a.img\n",
		"carriage ret":   hashA + " *a.img\r\n",
		"control char":   hashA + " *a\x00.img\n",
		"bad utf8":       hashA + " *a\xff.img\n",
		"listed twice":   hashA + " *a.img\n" + hashB + " *a.img\n",
		"gpg armour":     "-----BEGIN PGP SIGNED MESSAGE-----\n",
		"leading space":  " " + hashA + " *a.img\n",
		"too short line": "abc\n",
	} {
		if _, err := Parse([]byte(in)); err == nil {
			t.Errorf("%s: parsed, want an error", name)
		}
	}
}

func TestParseRefusesTooLarge(t *testing.T) {
	big := bytes.Repeat([]byte("\n"), MaxSize+1)
	if _, err := Parse(big); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("got %v, want ErrTooLarge", err)
	}
	if _, err := ParseReader(bytes.NewReader(big)); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("reader: got %v, want ErrTooLarge", err)
	}
}

func TestHashAndVerifyFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "f")
	content := bytes.Repeat([]byte("aviary"), 100000)
	if err := os.WriteFile(path, content, 0o600); err != nil {
		t.Fatal(err)
	}
	want := Digest(sha256.Sum256(content))
	got, n, err := HashFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if got != want || n != int64(len(content)) {
		t.Fatalf("got %s and %d bytes, want %s and %d", got, n, want, len(content))
	}
	if _, err := VerifyFile(path, want); err != nil {
		t.Fatal(err)
	}
	other := want
	other[0] ^= 1
	if _, err := VerifyFile(path, other); !errors.Is(err, ErrMismatch) {
		t.Fatalf("got %v, want ErrMismatch", err)
	}
}

func TestParseDigest(t *testing.T) {
	if _, err := ParseDigest(hashA); err != nil {
		t.Fatal(err)
	}
	if _, err := ParseDigest(hashA + "0"); err == nil {
		t.Fatal("65 digits parsed")
	}
}

// FuzzSums checks that Parse never panics and that whatever it accepts
// survives a Format and Parse round trip unchanged.
func FuzzSums(f *testing.F) {
	f.Add([]byte(sample))
	f.Add([]byte(""))
	f.Add([]byte("\n\n"))
	f.Add([]byte(hashA + " *a b c.img\n"))
	f.Add([]byte(hashA + "  a.img\n" + hashA + " *a.img\n"))
	f.Add([]byte(hashA + " *a.img\n" + hashA + " *a.img\n"))
	f.Fuzz(func(t *testing.T, data []byte) {
		entries, err := Parse(data)
		if err != nil {
			return
		}
		again, err := Parse(Format(entries))
		if err != nil {
			t.Fatalf("formatted output does not parse: %v", err)
		}
		if len(entries) == 0 && len(again) == 0 {
			return
		}
		if !reflect.DeepEqual(entries, again) {
			t.Fatalf("round trip changed the entries:\n%+v\n%+v", entries, again)
		}
		for _, e := range entries {
			d, err := Find(entries, e.Name)
			if err != nil || d != e.Digest {
				t.Fatalf("Find(%q) = %s, %v", e.Name, d, err)
			}
		}
	})
}
