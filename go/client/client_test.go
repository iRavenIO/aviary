package client

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client/internal/stand"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/record"
)

const fixtures = "../../tests/fixtures"

func open(t *testing.T, p *stand.Place, pinned stand.Keys) *Client {
	t.Helper()
	place, err := ReadPlace(p.File(pinned))
	if err != nil {
		t.Fatal(err)
	}
	c, err := place.Open()
	if err != nil {
		t.Fatal(err)
	}
	c.pause = time.Millisecond
	return c
}

func soon(t *testing.T) context.Context {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	t.Cleanup(cancel)
	return ctx
}

var npm = Secret{Name: "npm", Use: SecretUse{Hosts: []string{"npm.example.com"}, Header: "authorization", Format: "Bearer {secret}"}}

func command(secrets ...Secret) Request {
	return Request{Program: Program{Kind: "command", Argv: []string{"make", "test"}}, Interaction: "none", Life: "task", Secrets: secrets}
}

// The whole way, also when every first answer gets lost on its way back.
func TestARunWithEverything(t *testing.T) {
	for _, lost := range []bool{false, true} {
		p := stand.New(t, fixtures)
		p.Lost = lost
		c, ctx := open(t, p, p.Core), soon(t)
		big := bytes.Repeat([]byte("0123456789abcdef"), (2*partBytes+4096)/16)
		request := command(npm)
		request.Inputs = &Inputs{Files: &Files{Kind: "archive", Bytes: int64(len(big)), Digest: Digest(big)}}
		run, err := c.Create(ctx, request, "")
		if err != nil {
			t.Fatal(err)
		}
		if state, err := c.States(ctx, run.ID, func(s string) bool { return s == "waiting" }); err != nil || state != "waiting" {
			t.Fatal(state, err)
		}
		if err := c.SendInput(ctx, run.ID, "files", Input{bytes.NewReader(big), int64(len(big))}); err != nil {
			t.Fatal(err)
		}
		if err := c.SendSecrets(ctx, run, request.Secrets, map[string][]byte{"npm": []byte("the value")}); err != nil {
			t.Fatal(err)
		}
		if p.Runs() != 1 || !bytes.Equal(p.Input("files"), big) || p.Secrets()["npm"] != "the value" {
			t.Errorf("lost=%v: %d runs, %d bytes, %v", lost, p.Runs(), len(p.Input("files")), p.Secrets())
		}
	}
}

// Whatever is wrong with the signed key, no secret leaves this machine.
func TestASecretGoesToAKeyOfThePinnedCoreOnly(t *testing.T) {
	other := stand.TestKeys(t, fixtures, 1)
	body := func(name string, value any) func(*stand.Place) {
		return func(p *stand.Place) { p.Statement = func(b map[string]any) { b[name] = value } }
	}
	past := time.Now().Add(-2 * time.Hour).UnixMicro()
	for name, change := range map[string]func(*stand.Place){
		"another core":  func(p *stand.Place) { p.Core = other },
		"one signature": func(p *stand.Place) { p.Core.Signers = p.Core.Signers[:1] },
		"the other one": func(p *stand.Place) { p.Core.Signers = p.Core.Signers[1:] },
		"no signature":  func(p *stand.Place) { p.Answer = func(a map[string]any) { a["signatures"] = []any{} } },
		"one good of two": func(p *stand.Place) {
			p.Core.Signers = []record.Signer{p.Core.Signers[0], other.Signers[1], other.Signers[0]}
		},
		"another run":                  body("run_id", "run_01HZ0000000000000000000001"),
		"the request of somebody else": body("request_digest", Digest([]byte("{}"))),
		"no request":                   func(p *stand.Place) { p.Statement = func(b map[string]any) { delete(b, "request_digest") } },
		"the same request by another":  body("created_by", "system:serviceaccount:ci:other"),
		"a creator of another form":    body("created_by", map[string]any{"kind": "key", "id": stand.Caller}),
		"nobody created it":            func(p *stand.Place) { p.Statement = func(b map[string]any) { delete(b, "created_by") } },
		"another schema": func(p *stand.Place) {
			p.Answer = func(a map[string]any) { a["statement"] = swap(a["statement"], "aviary-run-key", "aviary-seal/v1") }
		},
		"changed number": func(p *stand.Place) {
			p.Answer = func(a map[string]any) { a["statement"] = swap(a["statement"], `"keeper":1`, `"keeper":2`) }
		},
		"no number": body("keeper", "1"),
		"over": func(p *stand.Place) {
			p.Statement = func(b map[string]any) { b["ts"], b["expires"] = past, past+3_600_000_000 }
		},
		"for a year":       body("expires", time.Now().Add(365*24*time.Hour).UnixMicro()),
		"no end":           body("expires", ""),
		"no key":           body("keys", []any{}),
		"another use only": func(p *stand.Place) { p.Statement = func(b map[string]any) { b["keys"] = b["keys"].([]any)[:1] } },
		"two keys": func(p *stand.Place) {
			p.Statement = func(b map[string]any) { k := b["keys"].([]any); b["keys"] = append(k, k[1]) }
		},
		"no point": body("keys", []any{map[string]any{"use": "secret", "alg": "mlkem1024-p384", "public": make([]byte, 1665)}}),
	} {
		t.Run(name, func(t *testing.T) {
			p := stand.New(t, fixtures)
			pinned := p.Core
			change(p)
			c, ctx := open(t, p, pinned), soon(t)
			run, err := c.Create(ctx, command(npm), "")
			if err != nil {
				t.Fatal(err)
			}
			err = c.SendSecrets(ctx, run, []Secret{npm}, map[string][]byte{"npm": []byte("the value")})
			if err == nil || !strings.HasPrefix(err.Error(), "no secret is sent") || len(p.Secrets()) != 0 {
				t.Errorf("%v, the place has %v", err, p.Secrets())
			}
		})
	}
}

// A run that this client did not create gets no secret, whatever its key says.
func TestARunThatWasOnlyRead(t *testing.T) {
	p := stand.New(t, fixtures)
	c, ctx := open(t, p, p.Core), soon(t)
	if _, err := c.Create(ctx, command(npm), ""); err != nil {
		t.Fatal(err)
	}
	run, err := c.Get(ctx, stand.Run)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.SendSecrets(ctx, run, []Secret{npm}, map[string][]byte{"npm": []byte("v")}); err == nil || len(p.Secrets()) > 0 {
		t.Error(err, p.Secrets())
	}
	// Nothing equals nothing, and proves nothing.
	p.Statement = func(b map[string]any) { delete(b, "request_digest") }
	if err := c.SendSecrets(ctx, run, []Secret{npm}, map[string][]byte{"npm": []byte("v")}); err == nil || len(p.Secrets()) > 0 {
		t.Error(err, p.Secrets())
	}
}

func swap(statement any, from, to string) any {
	return bytes.Replace(statement.([]byte), []byte(from), []byte(to), 1)
}

// A value opens for the request that the person made, and for no other list of hosts or run.
func TestASecretIsBoundToItsHosts(t *testing.T) {
	p := stand.New(t, fixtures)
	c, ctx := open(t, p, p.Core), soon(t)
	evil := npm
	evil.Use.Hosts = []string{"evil.example.com"}
	run, err := c.Create(ctx, command(evil), "") // as if somebody between had changed the request
	if err != nil {
		t.Fatal(err)
	}
	var said *Error
	if err := c.SendSecrets(ctx, run, []Secret{npm}, map[string][]byte{"npm": []byte("v")}); !errors.As(err, &said) || said.Code != "secret_unreadable" {
		t.Error(err)
	}
	a, _ := secretInfo(run.ID, npm)
	b, _ := secretInfo("run_01HZ0000000000000000000001", npm)
	if bytes.Equal(a, b) || !strings.HasPrefix(string(a), "aviary-secret/v1\n{\"run_id\":\"") {
		t.Errorf("%s", a)
	}
}

func TestNoSecretWithoutAPin(t *testing.T) {
	p := stand.New(t, fixtures)
	c, ctx := open(t, p, p.Core), soon(t)
	c.core = nil
	if _, err := c.Create(ctx, command(npm), ""); err == nil || p.Runs() != 0 {
		t.Error("a run with a secret was created", err)
	}
	if err := c.SendSecrets(ctx, Run{ID: stand.Run}, []Secret{npm}, nil); err == nil || !strings.HasPrefix(err.Error(), "no secret is sent") {
		t.Error(err)
	}
	if _, _, err := c.Verify(nil, stand.Run); err == nil {
		t.Error("a log was checked with no key")
	}
}

func TestReadCore(t *testing.T) {
	core, other := stand.TestKeys(t, fixtures, 0), stand.TestKeys(t, fixtures, 1)
	text, fingerprint := core.Identity(t)
	_, wrong := other.Identity(t)
	if _, err := ReadCore(text, fingerprint); err != nil {
		t.Error(err)
	}
	if _, err := ReadCore(text, wrong); err == nil {
		t.Error("the identity of another core was taken")
	}
	half := stand.Keys{Public: core.Public[:1]}
	if text, fingerprint = half.Identity(t); true {
		if _, err := ReadCore(text, fingerprint); err == nil {
			t.Error("a core with one key was taken")
		}
	}
}

func TestPlaceFile(t *testing.T) {
	dir := t.TempDir()
	write := func(name, text string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	if _, err := ReadPlace(write("a", `{"server":"https://a","fingerprnt":"x"}`)); err == nil {
		t.Error("a member that is not known was taken")
	}
	for _, server := range []string{"http://a.example.com", "a.example.com", "https://user:pw@a.example.com", "https://a.example.com?x=1", ""} {
		if _, err := (Place{Server: server}).Open(); err == nil {
			t.Error(server, "was taken")
		}
	}
	if _, err := (Place{Server: "https://a.example.com", Fingerprint: "sha384:00"}).Open(); err == nil {
		t.Error("a fingerprint without an identity was taken")
	}
	c, err := Place{Server: "https://a.example.com", TokenFile: write("t", "one\ntwo")}.Open()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.token(); err == nil {
		t.Error("two lines are no token")
	}
}

// The token and a prompt go to the server of the place and to nobody it names.
func TestNoRedirect(t *testing.T) {
	p := stand.New(t, fixtures)
	c := open(t, p, p.Core)
	if err := c.http.CheckRedirect(nil, nil); err == nil {
		t.Error("the client goes where the place sends it")
	}
	// The certificate of the stand is not one of the system.
	alone, err := Place{Server: p.URL}.Open()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := alone.Get(soon(t), stand.Run); err == nil {
		t.Error("a server with a certificate that nobody vouches for was believed")
	}
}

func TestFollow(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Stdout, p.Stderr = strings.Repeat("0123456789", 250_000), strings.Repeat("abc\n", 1000)
	p.Piece, p.CutAfter = 32_000, 7
	c := open(t, p, p.Core)
	var out, trouble bytes.Buffer
	if err := c.NewStream(stand.Run, Output{Stdout: &out, Stderr: &trouble}).Follow(soon(t)); err != nil {
		t.Fatal(err)
	}
	if out.String() != p.Stdout || trouble.String() != p.Stderr {
		t.Errorf("%d of %d and %d of %d bytes", out.Len(), len(p.Stdout), trouble.Len(), len(p.Stderr))
	}
}

func TestAGapIsTold(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Stdout, p.Kept = strings.Repeat("0123456789", 300_000), 2_000_005
	c := open(t, p, p.Core)
	var out bytes.Buffer
	lost := uint64(0)
	if err := c.NewStream(stand.Run, Output{Stdout: &out, Stderr: &out, Gap: func(n uint64) { lost += n }}).Follow(soon(t)); err != nil {
		t.Fatal(err)
	}
	if lost != 2_000_005 || out.String() != p.Stdout[p.Kept:] {
		t.Error(lost, out.Len())
	}
}

// Frames that break the text of the API are no output.
func TestBadFrames(t *testing.T) {
	attached := append([]byte{0x81}, `{"stdout_position":0,"stderr_position":0}`...)
	at := func(kind byte, position byte, more string) []byte {
		return append([]byte{kind, 0, 0, 0, 0, 0, 0, 0, position}, more...)
	}
	for name, frames := range map[string][][]byte{
		"output first":   {at(0x82, 0, "x")},
		"attached twice": {attached, attached},
		"a hole":         {attached, at(0x82, 5, "x")},
		"again":          {attached, at(0x82, 0, "abc"), at(0x82, 0, "abc")},
		"short":          {attached, {0x82, 0}},
		"empty":          {{}},
		"wrong end":      {attached, {0x86, 1, 0, 0, 0, 0, 0, 0, 0, 9}},
		"stream 9":       {attached, {0x86, 9, 0, 0, 0, 0, 0, 0, 0, 0}},
		"gap back":       {attached, at(0x82, 0, "abc"), {0x84, 1, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 1}},
	} {
		var out, sent bytes.Buffer
		s := &stream{to: Output{Stdout: &out, Stderr: &out}}
		var err error
		for _, f := range frames {
			if _, err = s.take(f, &socket{w: &sent}); err != nil {
				break
			}
		}
		if !errors.Is(err, errFrame) {
			t.Error(name, err)
		}
	}
}

func TestParts(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Parts = map[string]string{"patch": strings.Repeat("line\n", 500)}
	c, ctx, dir := open(t, p, p.Core), soon(t), t.TempDir()
	r, err := c.Result(ctx, stand.Run)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "patch")
	if err := c.FetchPart(ctx, stand.Run, r.Parts[0], path); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != p.Parts["patch"] {
		t.Errorf("%d bytes", len(got))
	}
	if err := c.FetchPart(ctx, stand.Run, r.Parts[0], path); !errors.Is(err, os.ErrExist) {
		t.Error("a file that was there was written over:", err)
	}
	for _, lie := range []string{strings.Repeat("lies\n", 500), strings.Repeat("line\n", 501), "short"} {
		p.Lie = lie
		to := filepath.Join(dir, "lie")
		if err := c.FetchPart(ctx, stand.Run, r.Parts[0], to); err == nil {
			t.Error("other bytes than the result names were taken")
		}
		if _, err := os.Lstat(to); !errors.Is(err, os.ErrNotExist) {
			t.Error("a part of a wrong file was left", err)
		}
	}
	if err := c.FetchPart(ctx, stand.Run, Part{Part: "../../x", Digest: Digest(nil)}, filepath.Join(dir, "x")); err == nil {
		t.Error("a part with another name was asked for")
	}
}

func TestVerify(t *testing.T) {
	p := stand.New(t, fixtures)
	good, err := os.ReadFile(filepath.Join(fixtures, "record-vectors", "chain", "base.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	c := open(t, p, p.Core)
	if v, ok, err := c.Verify(good, stand.Run); err != nil || !ok || v.Records != 8 {
		t.Error(v, ok, err)
	}
	if _, ok, _ := c.Verify(good, "run_01HZ0000000000000000000001"); ok {
		t.Error("the log of another run is good")
	}
	if _, ok, _ := open(t, p, stand.TestKeys(t, fixtures, 1)).Verify(good, stand.Run); ok {
		t.Error("the log of another core is good")
	}
	if _, ok, _ := c.Verify(bytes.Replace(good, []byte(`"outcome":"ok"`), []byte(`"outcome":"no"`), 1), stand.Run); ok {
		t.Error("a changed log is good")
	}
	var cases struct {
		Cases []struct {
			File, Policy string
			Faults       []json.RawMessage
			SealedBy     []string `json:"key_ids"`
		}
	}
	text, err := os.ReadFile(filepath.Join(fixtures, "record-vectors", "exports", "cases.json"))
	if err != nil || json.Unmarshal(text, &cases) != nil || len(cases.Cases) < 20 {
		t.Fatal(err, len(cases.Cases))
	}
	for _, k := range cases.Cases {
		data, err := os.ReadFile(filepath.Join(fixtures, "record-vectors", k.File))
		if err != nil {
			t.Fatal(err)
		}
		if _, ok, _ := c.Verify(data, stand.Run); ok && len(k.Faults) > 0 {
			t.Error(k.File, "is good, and the vectors say", k.Faults)
		}
	}
}

// The requests and answers in the examples of the API pass through the types of this package.
func TestExamples(t *testing.T) {
	seen := 0
	for _, name := range []string{"command-run.json", "agent-run.json"} {
		text, err := os.ReadFile(filepath.Join("../../api/run/v1/examples", name))
		if err != nil {
			t.Fatal(err)
		}
		var file struct {
			Exchanges []struct {
				Operation         string
				Status            int
				Request, Response json.RawMessage
			}
		}
		if err := json.Unmarshal(text, &file); err != nil {
			t.Fatal(err)
		}
		for _, x := range file.Exchanges {
			switch {
			case x.Operation == "createRun" && x.Status == 201:
				var r Request
				if err := json.Unmarshal(x.Request, &r); err != nil {
					t.Fatal(err)
				}
				again, _ := json.Marshal(r)
				if a, b := canonical(t, x.Request), canonical(t, again); a != b {
					t.Errorf("%s: the request\n%s\nbecame\n%s", name, a, b)
				}
				seen++
			case x.Operation == "getRun" && x.Status == 200:
				var r Run
				if err := json.Unmarshal(x.Response, &r); err != nil || !record.IsRunID(r.ID) || r.State == "" || r.State == "waiting" && r.WaitingFor == nil {
					t.Error(err, r)
				}
				seen++
			case x.Operation == "getResult":
				var r Result
				if err := json.Unmarshal(x.Response, &r); err != nil || len(r.Parts) == 0 {
					t.Error(err, r)
				}
				seen++
			}
		}
	}
	if seen < 6 {
		t.Error("only", seen, "examples were held against the types")
	}
}

func canonical(t *testing.T, text []byte) string {
	t.Helper()
	value, err := record.ParsePlain(text, 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	out, err := value.Canonical()
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func TestClean(t *testing.T) {
	const evil = "a\x1b[2Jb\x1b]52;c;ZXZpbA==\x07 \u202egnp.exe \u009b31m\r\nnext\tcol\rback \xff\xe2\x80\x8b\xf0\x9f\x98\x80 é\u2028"
	const want = "a\\u{1B}[2Jb\\u{1B}]52;c;ZXZpbA==\\u{7} \\u{202E}gnp.exe \\u{9B}31m\nnext\tcol\\u{D}back \\x{FF}\\u{200B}\U0001f600 é\\u{2028}"
	for size := 1; size <= len(evil); size++ {
		var out bytes.Buffer
		c := NewClean(&out)
		for text := evil; text != ""; {
			n := min(size, len(text))
			if got, err := c.Write([]byte(text[:n])); err != nil || got != n {
				t.Fatal(got, err)
			}
			text = text[n:]
		}
		if err := c.Close(); err != nil || out.String() != want {
			t.Fatalf("in pieces of %d:\n%q\n%q", size, out.String(), want)
		}
	}
	var out bytes.Buffer
	c := NewClean(&out)
	_, _ = c.Write([]byte("end\xe2\x80"))
	_ = c.Close()
	if out.String() != `end\x{E2}\x{80}` {
		t.Errorf("%q", out.String())
	}
}

func TestCleanJSON(t *testing.T) {
	const text = "{\"a\":\"\u009b31m\u202e\x7f\U000e0001 é\"}"
	got := CleanJSON([]byte(text))
	var a, b map[string]string
	if json.Unmarshal([]byte(text), &a) != nil || json.Unmarshal(got, &b) != nil || a["a"] != b["a"] {
		t.Errorf("%s", got)
	}
	if strings.ContainsFunc(string(got), func(r rune) bool { return !draws(r) }) || !strings.Contains(string(got), "é") {
		t.Errorf("%q", got)
	}
	if got := CleanJSON([]byte("\"\x9b\"")); string(got) != `"\ufffd"` {
		t.Errorf("%q", got)
	}
}

func TestAnErrorOfThePlaceIsShownSafely(t *testing.T) {
	e := &Error{Status: 422, Code: "x\x1b", Message: "\x1b[2J\u202e"}
	if text := e.Error(); strings.ContainsFunc(text, func(r rune) bool { return !draws(r) }) {
		t.Errorf("%q", text)
	}
}

func TestEvents(t *testing.T) {
	if err := events(strings.NewReader("data: "+strings.Repeat("x", 300<<10)+"\n"), nil); !errors.Is(err, errStream) {
		t.Error("a line without an end is kept in memory:", err)
	}
	if _, ok := bytesOf(record.TextValue(base64.StdEncoding.EncodeToString([]byte("abcd")) + "\n")); ok {
		t.Error("two texts stand for the same bytes")
	}
}

// TestTheClientTakesWhatTheCoreSigns: the statement is made by the code of the core itself, so the two cannot drift apart.
func TestTheClientTakesWhatTheCoreSigns(t *testing.T) {
	now := time.Now()
	for name, c := range map[string]struct {
		change func(*runkey.Statement)
		takes  bool
	}{
		"the run":             {func(*runkey.Statement) {}, true},
		"another request":     {func(s *runkey.Statement) { s.Request = Digest([]byte("{}")) }, false},
		"another creator":     {func(s *runkey.Statement) { s.Creator = "bob" }, false},
		"made by no request":  {func(s *runkey.Statement) { s.Request, s.Creator = "", "" }, false},
		"another run":         {func(s *runkey.Statement) { s.Run = "run_01HZ0000000000000000000001" }, false},
		"no key for a secret": {func(s *runkey.Statement) { s.Keys = s.Keys[:1] }, false},
	} {
		t.Run(name, func(t *testing.T) {
			p := stand.New(t, fixtures)
			p.Sign = func(request string, key []byte) []byte {
				session, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
				if err != nil {
					t.Fatal(err)
				}
				point, err := session.PublicKey.Bytes()
				if err != nil {
					t.Fatal(err)
				}
				s := runkey.Statement{Sender: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10", Run: stand.Run, Request: request, Creator: stand.Caller, Keeper: 1,
					Made: now, Expires: now.Add(time.Hour), Keys: []runkey.Key{{Use: runkey.UseSession, Alg: runkey.AlgSession, Public: point[1:]}, {Use: runkey.UseSecret, Alg: runkey.AlgSecret, Public: key}}}
				c.change(&s)
				signed, err := runkey.Sign(s, p.Core.Signers...)
				if err != nil {
					t.Fatal(err)
				}
				return signed
			}
			client, ctx := open(t, p, p.Core), soon(t)
			run, err := client.Create(ctx, command(npm), "")
			if err != nil {
				t.Fatal(err)
			}
			if err := client.SendSecrets(ctx, run, []Secret{npm}, map[string][]byte{"npm": []byte("the value")}); (err == nil) != c.takes || (p.Secrets()["npm"] != "") != c.takes {
				t.Errorf("%v, the place has %v", err, p.Secrets())
			}
		})
	}
	if runkey.DigestOfRequest([]byte("{}")) != Digest([]byte("{}")) {
		t.Error("the core and the client count another digest")
	}
}

// A place whose file does not say who the caller is gets no secret, also when nobody is named in the statement.
func TestNoSecretWithoutTheOwnName(t *testing.T) {
	p := stand.New(t, fixtures)
	for _, statement := range []func(map[string]any){nil, func(b map[string]any) { delete(b, "created_by") }, func(b map[string]any) { b["created_by"] = "" }} {
		p.Statement = statement
		c, ctx := open(t, p, p.Core), soon(t)
		run, err := c.Create(ctx, command(npm), "")
		if err != nil {
			t.Fatal(err)
		}
		c.caller = ""
		if _, err := c.Create(ctx, command(npm), ""); err == nil {
			t.Error("a run with a secret was created that can never get it")
		}
		if err := c.SendSecrets(ctx, run, []Secret{npm}, map[string][]byte{"npm": []byte("v")}); err == nil || len(p.Secrets()) > 0 {
			t.Error(err, p.Secrets())
		}
	}
}
