package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"net"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

// The client of the run API takes the identity file of this program, asks this program for the log of a run, and finds
// it good. It has no session of its own yet, so a relay of this test gives it one: it has a key with an access, and
// changes nothing.
func TestTheClientVerifiesALogOfThisCore(t *testing.T) {
	s := newStand(t)
	var file, said bytes.Buffer
	must(0, writeIdentity(core.FileKeys(s.settings.keys), &file, &said))
	_, fingerprint, _ := strings.Cut(strings.TrimSpace(said.String()), ": ")
	for _, name := range []string{"ml-dsa-87", "ecdsa-p384", "store-key"} {
		raw := must(os.ReadFile(filepath.Join(s.settings.keys, name)))
		if bytes.Contains(file.Bytes(), []byte(base64.StdEncoding.EncodeToString(raw))) || bytes.Contains(file.Bytes(), raw) {
			t.Error("the public file has the private key", name)
		}
	}

	keeper, person := must(session.NewKey()), must(session.NewKey())
	from := time.Now().UTC().Add(-time.Second)
	s.write("configmaps/run-u1/run.json", string(must(json.Marshal(map[string]any{"id": run1, "uid": "u1", "created_by": "alice",
		"created_at": from.Format(time.RFC3339), "keeper": 1, "keeper_key": session.PinOf(keeper.Leaf),
		"access": []any{map[string]any{"name": "a", "public_key": base64.StdEncoding.EncodeToString(person.Leaf.RawSubjectPublicKeyInfo), "role": "use",
			"created_by": "alice", "created_at": from.Format(time.RFC3339), "expires_at": from.Add(time.Hour).Format(time.RFC3339)}}}))))
	s.start()
	k := intake.NewClient(s.records, keeper, fingerprint)
	defer k.Close()
	spool := strings.Repeat("ab", 16)
	must(k.Hello(t.Context(), intake.Hello{Spool: spool}))
	must(k.Send(t.Context(), intake.Batch{Spool: spool, First: 1, Items: []intake.Item{start(), {Kind: intake.ItemEnd, End: record.End{State: "completed"}}}}))

	relay := httptest.NewTLSServer(&httputil.ReverseProxy{
		Transport: session.Client{Own: person, Fingerprint: fingerprint}.Transport(new(net.Dialer).DialContext, 4),
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(must(url.Parse("https://" + s.calls)))
			r.Out.URL.Path = strings.TrimPrefix(r.In.URL.Path, "/v1alpha1")
		}})
	defer relay.Close()
	folder := t.TempDir()
	write := func(name string, text []byte) string {
		must(0, os.WriteFile(filepath.Join(folder, name), text, 0o600))
		return name
	}
	place := client.Place{Server: relay.URL, Fingerprint: fingerprint,
		CAFile:       filepath.Join(folder, write("ca.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: relay.Certificate().Raw}))),
		IdentityFile: filepath.Join(folder, write("core.json", file.Bytes()))}
	c := must(place.Open())
	log, err := c.Export(t.Context(), run1, false)
	if err != nil {
		t.Fatal(err)
	}
	if verdict, good, err := c.Verify(log, run1); err != nil || !good || verdict.Records != 2 {
		t.Errorf("%+v %v %v", verdict, good, err)
	}
	if verdict, good, err := c.Verify(bytes.Replace(log, []byte("completed"), []byte("failed"), 1), run1); err == nil && good {
		t.Errorf("a changed log is good: %+v", verdict)
	}
	// The file of another core does not fit the fingerprint.
	other := t.TempDir()
	must(core.MakeFileKeys(other))
	file.Reset()
	must(0, writeIdentity(core.FileKeys(other), &file, &said))
	write("core.json", file.Bytes())
	if _, err := place.Open(); err == nil {
		t.Error("the identity of another core was taken")
	}
}
