package wire

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"strings"
	"testing"
)

// forbidden lists every form of the fake secrets a leak could take.
func forbidden(t *testing.T) []string {
	ca := fixtureCA(t)
	return []string{
		marker,
		hex.EncodeToString([]byte(marker)),
		base64.StdEncoding.EncodeToString([]byte(marker)),
		base64.StdEncoding.EncodeToString(ca.keyDER),
		hex.EncodeToString(ca.keyDER),
		string(ca.keyDER),
		fmt.Sprintf("%v", ca.keyDER),
	}
}

func assertNoSecret(t *testing.T, where, out string) {
	t.Helper()
	for _, f := range forbidden(t) {
		if strings.Contains(out, f) {
			t.Fatalf("%s shows a secret: %q", where, out)
		}
	}
}

func secretHolders(t *testing.T) []any {
	inj := InjectorConfig{Credentials: []Credential{sampleCredential()}}
	sc := SetCredential{Slot: "anthropic", Secret: NewSecret([]byte(marker))}
	return []any{
		NewSecret([]byte(marker)), sampleCredential(), inj, &inj,
		[]Message{inj}, map[string]any{"m": inj}, sc, &sc, []Message{sc},
	}
}

func TestSecretNeverPrinted(t *testing.T) {
	verbs := []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%X", "%d", "%T %v", "%10.3v"}
	for i, h := range secretHolders(t) {
		for _, v := range verbs {
			assertNoSecret(t, fmt.Sprintf("holder %d with %s", i, v), fmt.Sprintf(v, h))
		}
		assertNoSecret(t, "Sprint", fmt.Sprint(h))
		assertNoSecret(t, "Sprintln", fmt.Sprintln(h))
		j, err := json.Marshal(h)
		if err != nil {
			t.Fatal(err)
		}
		assertNoSecret(t, "json.Marshal", string(j))
	}
	if s := NewSecret([]byte(marker)).String(); s != SecretMask {
		t.Fatalf("String() = %q", s)
	}
}

func TestSecretNeverLogged(t *testing.T) {
	for _, h := range secretHolders(t) {
		var jb, tb bytes.Buffer
		slog.New(slog.NewJSONHandler(&jb, nil)).Info("m", "value", h, slog.Any("any", h))
		slog.New(slog.NewTextHandler(&tb, nil)).Info("m", "value", h)
		assertNoSecret(t, "slog JSON", jb.String())
		assertNoSecret(t, "slog text", tb.String())
		if !strings.Contains(jb.String()+tb.String(), SecretMask) {
			t.Fatalf("log line does not show the mask: %s", jb.String())
		}
	}
}

func TestSecretCannotBeUnmarshalled(t *testing.T) {
	var s Secret
	if err := json.Unmarshal([]byte(`"`+marker+`"`), &s); err == nil || s.Len() != 0 {
		t.Fatal("a Secret was filled by json.Unmarshal")
	}
}

func TestSecretWipe(t *testing.T) {
	s := NewSecret([]byte(marker))
	c := s
	s.Wipe()
	if bytes.Contains(c.Reveal(), []byte(marker)) {
		t.Fatal("copy kept the secret after Wipe")
	}
}

// Every error from a frame that holds the marker in any position must not
// quote it.
func TestErrorTextsCarryNoSecret(t *testing.T) {
	ca := fixtureCA(t)
	cert := strings.ReplaceAll(ca.certPEM, "\n", `\n`)
	cred := func(secret string) string {
		return `{"credentials":[{"slot":"a","kind":"header","header":"x-api-key","placeholder":"avx_ph_a_0123456789abcdef","secret":"` + secret + `"}],"allowPrivate":[],"blockRanges":0}`
	}
	frames := [][]byte{
		frameOf("injector-config", cred(marker+`\r\n`)),
		frameOf("injector-config", cred(strings.Repeat(marker, MaxCredentialBytes/len(marker)+1))),
		frameOf("injector-config", cred(marker)+" "+marker),
		frameOf("injector-config", strings.Replace(cred(marker), `"slot":"a"`, `"slot":"`+marker+`"`, 1)),
		frameOf("injector-config", strings.Replace(cred(marker), `"kind":"header"`, `"kind":"`+marker+`"`, 1)),
		frameOf("injector-config", strings.Replace(cred(marker), `"secret":"`+marker+`"`, `"secret":["`+marker+`"]`, 1)),
		frameOf("injector-config", strings.Replace(cred(marker), `"slot"`, `"`+marker+`"`, 1)),
		frameOf("injector-config", strings.Replace(cred(marker), `"secret":"`+marker+`"`, `"secret":"`+marker+`","secret":"`+marker+`"`, 1)),
		// The removed ca-key message, with a key, is refused as unknown.
		frameOf("ca-key", `{"certificate":"`+cert+`","key":"`+base64.StdEncoding.EncodeToString(ca.keyDER)+`"}`),
		frameOf("ca-certificate", `{"certificate":"`+marker+`"}`),
		frameOf("ca-certificate", `{"certificate":"`+cert+`","key":"`+base64.StdEncoding.EncodeToString(ca.keyDER)+`"}`),
		[]byte(`{"version":1,"type":"` + marker + `","body":{}}`),
		[]byte(`{"version":1,"type":"stop","body":{},"` + marker + `":1}`),
		[]byte(`{"version":"` + marker + `","type":"stop","body":{}}`),
		[]byte(`{"version":1,"type":"stop","body":{"reason":"` + marker + `\u0000"}}`),
		[]byte(`{"version":1,"type":"stop","body":{"reason":"` + marker + `"}} ` + marker),
		[]byte(marker),
		frameOf("set-credential", `{"slot":"a","secret":"`+marker+`\r\n"}`),
		frameOf("set-credential", `{"slot":"a","secret":"`+strings.Repeat(marker, MaxCredentialBytes/len(marker)+1)+`"}`),
		frameOf("set-credential", `{"slot":"`+marker+`","secret":"`+marker+`"}`),
		frameOf("set-credential", `{"slot":"a","secret":"`+marker+`","`+marker+`":1}`),
		frameOf("set-credential", `{"slot":"a","secret":["`+marker+`"]}`),
		frameOf("set-credential", `{"slot":"a","secret":"`+marker+`","secret":"`+marker+`"}`),
	}
	for i, f := range frames {
		_, errC := DecodeControl(f)
		_, errR := DecodeRecord(f)
		if errC == nil {
			t.Fatalf("frame %d accepted", i)
		}
		assertNoSecret(t, fmt.Sprintf("frame %d control error", i), errC.Error())
		if errR != nil {
			assertNoSecret(t, fmt.Sprintf("frame %d record error", i), errR.Error())
		}
	}
	// Encode errors for bad secrets.
	for _, m := range []Message{
		InjectorConfig{Credentials: []Credential{{Slot: "a", Kind: "header", Header: "x-api-key", Placeholder: "avx_ph_a_0123456789abcdef", Secret: NewSecret([]byte(marker + "\n"))}}},
		CACertificate{Certificate: marker},
		SetCredential{Slot: "a", Secret: NewSecret([]byte(marker + "\n"))},
		SetCredential{Slot: "a b", Secret: NewSecret([]byte(marker))},
	} {
		_, err := Encode(m)
		if err == nil {
			t.Fatal("Encode accepted a bad message")
		}
		assertNoSecret(t, "encode error", err.Error())
	}
}
