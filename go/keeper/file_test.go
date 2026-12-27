package keeper

import (
	"context"
	"crypto/x509"
	"encoding/pem"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/link"
)

// The example beside the manifests is what this keeper reads.
func TestTheExampleOfThePod(t *testing.T) {
	t.Parallel()
	const example = "../../deploy/pod/run.example.json"
	f, err := ReadFile(example)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	identity, _, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	key, err := x509.MarshalPKCS8PrivateKey(identity.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	for name, b := range map[string]*pem.Block{"tls.crt": {Type: "CERTIFICATE", Bytes: identity.Certificate[0]}, "tls.key": {Type: "PRIVATE KEY", Bytes: key}} {
		if err := os.WriteFile(filepath.Join(dir, name), pem.EncodeToMemory(b), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	f.Link.Certificate, f.Link.Key, f.Folder = dir+"/tls.crt", dir+"/tls.key", dir+"/run"
	f.Link.Listen, f.Walls.Listen, f.Walls.Reports = PodIP+":0", []string{PodIP + ":0"}, PodIP+":0"
	for _, all := range [][]Target{f.Walls.Others, f.Walls.Nodes} {
		for i := range all {
			all[i].Confirmed = time.Now() // that of the example is over
		}
	}
	f.Session.Listen = PodIP + ":0"
	if _, err := f.Config("not an address"); err == nil {
		t.Error("a pod without an address")
	}
	// A later keeper has a key of its own for the core. One that cannot be read is not replaced by the other in silence.
	apart := f
	apart.Core.Certificate, apart.Core.Key = "/nowhere/tls.crt", "/nowhere/tls.key"
	if c, err := apart.Config("127.0.0.1"); err == nil {
		_, _ = c.Listener.Close(), c.Walls.Reports.Close()
		t.Error("the key for the core is not there, and nobody says so")
	}
	c, err := f.Config("127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _, _ = c.Listener.Close(), c.Walls.Reports.Close() }()
	if c.Walls.Listen[0] != "127.0.0.1:0" || c.Listener.Addr().(*net.TCPAddr).IP.String() != "127.0.0.1" {
		t.Errorf("%v %v", c.Walls.Listen, c.Listener.Addr())
	}
	c.Connect = func(context.Context) (*pod.Conns, error) { return &newHelpers(t).conns, nil }
	if _, err := New(c); err == nil {
		t.Fatal("the empty pin of the example was taken")
	}
	_, guest, err := link.NewIdentity()
	if err != nil {
		t.Fatal(err)
	}
	c.Guest, c.Walls.Probe, c.Dir = guest, guest, dir+"/run2"
	c.Walls.Listen = []string{"127.0.0.1:0"}
	k, err := New(c)
	if err != nil {
		t.Fatal(err)
	}
	k.Close()

	cert, err := x509.ParseCertificate(identity.Certificate[0])
	if err != nil {
		t.Fatal(err)
	}
	if len(PinText(cert)) != 2*len(link.Pin{}) {
		t.Error(PinText(cert))
	}

	whole, err := os.ReadFile(example)
	if err != nil {
		t.Fatal(err)
	}
	for name, bad := range map[string]string{
		"an unknown member": strings.Replace(string(whole), `"mac"`, `"guard": false, "mac"`, 1),
		"something after":   string(whole) + "{}",
	} {
		if err := os.WriteFile(dir+"/bad.json", []byte(bad), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := ReadFile(dir + "/bad.json"); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
}
