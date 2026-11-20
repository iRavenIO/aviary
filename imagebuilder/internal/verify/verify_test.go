package verify

import (
	"bytes"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ProtonMail/go-crypto/openpgp"
	"github.com/ProtonMail/go-crypto/openpgp/armor"
	"github.com/ProtonMail/go-crypto/openpgp/packet"

	"gitlab.com/koushamad/aviary/imagebuilder/keys"
)

// The fingerprint task 24 recorded for the bundled key.
const recordedFingerprint = "D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81"

// readReal returns Ubuntu's SHA256SUMS and SHA256SUMS.gpg of noble release-20261017.
func readReal(t testing.TB) (sums, sig []byte) {
	t.Helper()
	sums, err := os.ReadFile(filepath.Join("testdata", "SHA256SUMS"))
	if err != nil {
		t.Fatal(err)
	}
	sig, err = os.ReadFile(filepath.Join("testdata", "SHA256SUMS.gpg"))
	if err != nil {
		t.Fatal(err)
	}
	return sums, sig
}

func bundled(t testing.TB) *Verifier {
	t.Helper()
	v, err := Bundled()
	if err != nil {
		t.Fatalf("Bundled: %v", err)
	}
	return v
}

// testKey makes a fresh signing key and returns it with its armoured public key.
func testKey(t *testing.T) (*openpgp.Entity, []byte) {
	t.Helper()
	cfg := &packet.Config{Algorithm: packet.PubKeyAlgoEdDSA}
	e, err := openpgp.NewEntity("Aviary test", "", "test@example.invalid", cfg)
	if err != nil {
		t.Fatal(err)
	}
	var b bytes.Buffer
	w, err := armor.Encode(&b, openpgp.PublicKeyType, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := e.Serialize(w); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return e, b.Bytes()
}

func sign(t *testing.T, e *openpgp.Entity, msg []byte) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := openpgp.ArmoredDetachSign(&b, e, bytes.NewReader(msg), nil); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func flip(b []byte, i int) []byte {
	c := bytes.Clone(b)
	c[i] ^= 0x01
	return c
}

func TestBundledKeyHasTheRecordedFingerprint(t *testing.T) {
	v := bundled(t)
	if got := v.Fingerprint(); got != recordedFingerprint {
		t.Fatalf("fingerprint %s, want %s", got, recordedFingerprint)
	}
	if keys.UbuntuCloudImagesFingerprint != recordedFingerprint {
		t.Fatalf("keys.UbuntuCloudImagesFingerprint is %s", keys.UbuntuCloudImagesFingerprint)
	}
	ring, err := openpgp.ReadArmoredKeyRing(bytes.NewReader(keys.UbuntuCloudImages))
	if err != nil || len(ring) != 1 {
		t.Fatalf("the bundled key file: %d keys, %v", len(ring), err)
	}
	if !strings.Contains(strings.Join(identities(ring[0]), "\n"), "cdimage@ubuntu.com") {
		t.Errorf("identities %q do not name cdimage@ubuntu.com", identities(ring[0]))
	}
}

func identities(e *openpgp.Entity) []string {
	var out []string
	for name := range e.Identities {
		out = append(out, name)
	}
	return out
}

func TestRealUbuntuSignaturePasses(t *testing.T) {
	sums, sig := readReal(t)
	if err := bundled(t).VerifyDetached(sums, sig); err != nil {
		t.Fatalf("Ubuntu's own signature: %v", err)
	}
}

func TestRealUbuntuSumsWithOneChangedByteFail(t *testing.T) {
	sums, sig := readReal(t)
	v := bundled(t)
	for _, i := range []int{0, len(sums) / 2, len(sums) - 1} {
		if err := v.VerifyDetached(flip(sums, i), sig); !errors.Is(err, ErrSignature) {
			t.Errorf("byte %d changed: err = %v, want ErrSignature", i, err)
		}
	}
	if err := v.VerifyDetached(append(bytes.Clone(sums), '\n'), sig); !errors.Is(err, ErrSignature) {
		t.Errorf("one byte added: err = %v, want ErrSignature", err)
	}
	// A changed byte inside the signature's base64 body.
	body := bytes.Index(sig, []byte("\n\n")) + 10
	if err := v.VerifyDetached(sums, flip(sig, body)); err == nil {
		t.Error("a changed signature byte passed")
	}
}

func TestTestKeySignature(t *testing.T) {
	e, pub := testKey(t)
	v, err := New(pub, strings.ToLower(v4hex(e)))
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	msg := []byte("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef *fixture.img\n")
	sig := sign(t, e, msg)

	t.Run("good signature passes", func(t *testing.T) {
		if err := v.VerifyDetached(msg, sig); err != nil {
			t.Fatal(err)
		}
	})
	t.Run("changed byte fails", func(t *testing.T) {
		for i := range msg {
			if err := v.VerifyDetached(flip(msg, i), sig); !errors.Is(err, ErrSignature) {
				t.Fatalf("byte %d changed: err = %v", i, err)
			}
		}
	})
	t.Run("another key fails", func(t *testing.T) {
		other, _ := testKey(t)
		if err := v.VerifyDetached(msg, sign(t, other, msg)); !errors.Is(err, ErrSignature) {
			t.Fatalf("err = %v, want ErrSignature", err)
		}
	})
	t.Run("the bundled key refuses a good signature of another key", func(t *testing.T) {
		if err := bundled(t).VerifyDetached(msg, sig); !errors.Is(err, ErrSignature) {
			t.Fatalf("err = %v, want ErrSignature", err)
		}
	})
	t.Run("a binary signature is refused", func(t *testing.T) {
		var b bytes.Buffer
		if err := openpgp.DetachSign(&b, e, bytes.NewReader(msg), nil); err != nil {
			t.Fatal(err)
		}
		if err := v.VerifyDetached(msg, b.Bytes()); err == nil {
			t.Fatal("a signature that is not armoured passed")
		}
	})
	t.Run("an oversize signature is refused", func(t *testing.T) {
		big := append(bytes.Clone(sig), bytes.Repeat([]byte("\n"), MaxSignatureBytes)...)
		if err := v.VerifyDetached(msg, big); !errors.Is(err, ErrSignature) {
			t.Fatalf("err = %v", err)
		}
	})
	t.Run("empty input is refused", func(t *testing.T) {
		if err := v.VerifyDetached(msg, nil); err == nil {
			t.Fatal("an empty signature passed")
		}
	})
}

func v4hex(e *openpgp.Entity) string {
	return strings.ToUpper(hex.EncodeToString(e.PrimaryKey.Fingerprint))
}

func TestNewRefusesAnyOtherKey(t *testing.T) {
	e, pub := testKey(t)
	_, pub2 := testKey(t)

	if _, err := New(pub, recordedFingerprint); !errors.Is(err, ErrKey) {
		t.Errorf("a key with another fingerprint: err = %v, want ErrKey", err)
	}
	if _, err := New(keys.UbuntuCloudImages, v4hex(e)); !errors.Is(err, ErrKey) {
		t.Errorf("the bundled key under the test fingerprint: err = %v, want ErrKey", err)
	}
	two := append(append(bytes.Clone(pub), '\n'), pub2...)
	if ring, err := openpgp.ReadArmoredKeyRing(bytes.NewReader(two)); err == nil && len(ring) == 2 {
		if _, err := New(two, v4hex(e)); !errors.Is(err, ErrKey) {
			t.Errorf("two keys: err = %v, want ErrKey", err)
		}
	}
	var priv bytes.Buffer
	w, _ := armor.Encode(&priv, openpgp.PrivateKeyType, nil)
	if err := e.SerializePrivate(w, nil); err != nil {
		t.Fatal(err)
	}
	_ = w.Close()
	if _, err := New(priv.Bytes(), v4hex(e)); !errors.Is(err, ErrKey) {
		t.Errorf("a private key: err = %v, want ErrKey", err)
	}
	for name, in := range map[string][]byte{"empty": nil, "not armoured": []byte("not a key")} {
		if _, err := New(in, recordedFingerprint); !errors.Is(err, ErrKey) {
			t.Errorf("%s: err = %v, want ErrKey", name, err)
		}
	}
	if _, err := New(keys.UbuntuCloudImages, "not hex"); !errors.Is(err, ErrKey) {
		t.Errorf("a fingerprint that is not hex: err = %v", err)
	}
	if _, err := New(keys.UbuntuCloudImages, "D2EB 4462 6FDD C30B 513D 5BB7 1A5D 6C4C 7DB8 7C81"); err != nil {
		t.Errorf("the fingerprint with spaces: %v", err)
	}
}

// FuzzVerify feeds the parser any signature. Nothing may panic, and nothing but Ubuntu's own
// signature may pass for the real SHA256SUMS.
func FuzzVerify(f *testing.F) {
	sums, sig := readReal(f)
	v := bundled(f)
	f.Add(sig)
	f.Add([]byte("-----BEGIN PGP SIGNATURE-----\n\n-----END PGP SIGNATURE-----\n"))
	f.Add([]byte{})
	f.Fuzz(func(t *testing.T, s []byte) {
		err := v.VerifyDetached(sums, s)
		if err == nil && !bytes.Equal(s, sig) {
			// Armour allows other headers and line breaks, so a different encoding of the
			// same signature may pass. Anything else must not.
			if _, e := armor.Decode(bytes.NewReader(s)); e != nil {
				t.Fatalf("an input that is not armour passed: %q", s)
			}
		}
	})
}
