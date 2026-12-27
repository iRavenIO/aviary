package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/iRavenIO/aviary/imagebuilder/internal/fetch"
	"github.com/iRavenIO/aviary/imagebuilder/internal/seed"
	"github.com/iRavenIO/aviary/imagebuilder/internal/sums"
	"github.com/iRavenIO/aviary/imagebuilder/internal/verify"
)

const fixtureSig = "fixture detached signature"

type fakeVerifier struct{ signed []byte }

func (f fakeVerifier) VerifyDetached(signed, sig []byte) error {
	if !bytes.Equal(signed, f.signed) || string(sig) != fixtureSig {
		return errors.New("bad signature")
	}
	return nil
}

// fixtureServer serves a release folder from a local test TLS server.
func fixtureServer(t *testing.T) (deps, []byte, *atomic.Int32) {
	t.Helper()
	image := bytes.Repeat([]byte("fixture image "), 10000)
	d := sha256.Sum256(image)
	sums := []byte(hex.EncodeToString(d[:]) + " *fixture.img\n")
	var hits atomic.Int32
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		switch r.URL.Path {
		case "/noble/20261114/SHA256SUMS":
			_, _ = w.Write(sums)
		case "/noble/20261114/SHA256SUMS.gpg":
			_, _ = w.Write([]byte(fixtureSig))
		case "/noble/20261114/fixture.img":
			_, _ = w.Write(image)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	return deps{
		source:   fetch.Source{BaseURL: srv.URL + "/noble/", Release: "20261114", Image: "fixture.img"},
		verifier: fakeVerifier{signed: sums},
		dial:     (&net.Dialer{}).DialContext,
		roots:    pool,
	}, image, &hits
}

// events parses stderr as JSON lines and returns the msg of each.
func events(t *testing.T, stderr string) []map[string]any {
	t.Helper()
	var out []map[string]any
	sc := bufio.NewScanner(strings.NewReader(stderr))
	for sc.Scan() {
		var m map[string]any
		if err := json.Unmarshal(sc.Bytes(), &m); err != nil {
			t.Fatalf("stderr line is not JSON: %q", sc.Text())
		}
		if m["helper"] != name {
			t.Fatalf("event without helper name: %q", sc.Text())
		}
		out = append(out, m)
	}
	return out
}

func hasEvent(evs []map[string]any, msg string) map[string]any {
	for _, e := range evs {
		if e["msg"] == msg {
			return e
		}
	}
	return nil
}

func TestVersion(t *testing.T) {
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"version"}, &out, &errOut, deps{}); code != exitOK {
		t.Fatalf("exit code %d", code)
	}
	if got, want := out.String(), "avx-imagebuilder 0.0.0\n"; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestUsageErrors(t *testing.T) {
	seedArgs := func(change map[string]string) []string {
		flags := map[string]string{
			"templates": "/t", "guest": "/g", "unit": "/u", "image-id": "base_1",
			"instance-id": "build_1", "agent": "claude-code", "agent-version": "1.2.3", "out": "/o.iso",
		}
		for k, v := range change {
			flags[k] = v
		}
		args := []string{"seed"}
		for k, v := range flags {
			if v != "-" {
				args = append(args, "-"+k, v)
			}
		}
		return args
	}
	for _, args := range [][]string{
		nil, {"nonsense"}, {"fetch"}, {"fetch", "-dir"}, {"fetch", "-dir", "/x", "extra"},
		{"convert"},
		{"convert", "-in", "/a.qcow2", "-out", "/b.raw"},
		{"convert", "-in", "/a.qcow2", "-out", "/b.raw", "-size", "0"},
		{"convert", "-in", "/a.qcow2", "-out", "/b.raw", "-size", "-5"},
		{"convert", "-in", "/a.qcow2", "-out", "/b.raw", "-size", "ten"},
		{"convert", "-in", "a.qcow2", "-out", "/b.raw", "-size", "10"},
		{"convert", "-in", "/a.qcow2", "-out", "b.raw", "-size", "10"},
		{"convert", "-in", "/a.qcow2", "-out", "/b.raw", "-size", "10", "extra"},
		{"convert", "-in", "/a.qcow2", "-out", "/b.raw", "-size", "10", "-nope"},
		{"seed"},
		seedArgs(map[string]string{"templates": "-"}),
		seedArgs(map[string]string{"guest": "-"}),
		seedArgs(map[string]string{"unit": "-"}),
		seedArgs(map[string]string{"image-id": "-"}),
		seedArgs(map[string]string{"instance-id": "-"}),
		seedArgs(map[string]string{"agent": "-"}),
		seedArgs(map[string]string{"agent-version": "-"}),
		seedArgs(map[string]string{"out": "-"}),
		seedArgs(map[string]string{"out": "o.iso"}),
		seedArgs(map[string]string{"guest": "g"}),
		append(seedArgs(nil), "extra"),
	} {
		var out, errOut bytes.Buffer
		if code := run(context.Background(), args, &out, &errOut, deps{}); code != exitUsage {
			t.Errorf("%q: exit code %d, want %d", args, code, exitUsage)
		}
	}
}

// TestProductDeps checks that the product checks signatures with the bundled
// key and downloads the pinned release.
func TestProductDeps(t *testing.T) {
	d, err := productDeps()
	if err != nil {
		t.Fatalf("productDeps: %v", err)
	}
	v, ok := d.verifier.(*verify.Verifier)
	if !ok || v == nil {
		t.Fatalf("product verifier %T", d.verifier)
	}
	if v.Fingerprint() != "D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81" {
		t.Fatalf("fingerprint %s", v.Fingerprint())
	}
	if d.dial == nil || d.roots != nil || d.source != fetch.Pinned {
		t.Fatalf("product deps %+v", d)
	}
	if err := d.source.Validate(); err != nil {
		t.Fatalf("the pinned source does not validate: %v", err)
	}
	if d.pins != seed.Pinned() {
		t.Fatalf("product pins %+v", d.pins)
	}

	// Ubuntu's real SHA256SUMS of the pinned release passes, names the pinned
	// image, and fails with one changed byte.
	signed, err := os.ReadFile("../../internal/verify/testdata/SHA256SUMS")
	if err != nil {
		t.Fatal(err)
	}
	sig, err := os.ReadFile("../../internal/verify/testdata/SHA256SUMS.gpg")
	if err != nil {
		t.Fatal(err)
	}
	if err := d.verifier.VerifyDetached(signed, sig); err != nil {
		t.Fatalf("the real signature: %v", err)
	}
	entries, err := sums.Parse(signed)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := sums.Find(entries, fetch.Pinned.Image); err != nil {
		t.Fatalf("SHA256SUMS of %s has no line for %s: %v", fetch.Pinned.Release, fetch.Pinned.Image, err)
	}
	changed := bytes.Clone(signed)
	changed[100] ^= 1
	if err := d.verifier.VerifyDetached(changed, sig); err == nil {
		t.Fatal("a changed SHA256SUMS passed")
	}
	// The fixture server's signature is not made by the bundled key.
	fx, _, _ := fixtureServer(t)
	fx.verifier = d.verifier
	dir := filepath.Join(t.TempDir(), "dl")
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"fetch", "-dir", dir}, &out, &errOut, fx); code != exitFailure {
		t.Fatalf("fetch with a signature of no trusted key: exit code %d", code)
	}
	if _, err := os.Stat(filepath.Join(dir, fetch.MarkerName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker exists: %v", err)
	}
}

func TestConvertCommand(t *testing.T) {
	in, err := filepath.Abs("../../internal/qcow/testdata/fixture.qcow2")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	outPath := filepath.Join(dir, "disk.raw")
	var out, errOut bytes.Buffer
	args := []string{"convert", "-in", in, "-out", outPath, "-size", "67108864"}
	if code := run(context.Background(), args, &out, &errOut, deps{}); code != exitOK {
		t.Fatalf("exit code %d, stderr %s", code, errOut.String())
	}
	var res map[string]any
	if err := json.Unmarshal(out.Bytes(), &res); err != nil {
		t.Fatalf("stdout %q: %v", out.String(), err)
	}
	if res["path"] != outPath || res["bytes"] != float64(64<<20) || res["virtualBytes"] != float64(1<<20) {
		t.Fatalf("result %v", res)
	}
	st, err := os.Stat(outPath)
	if err != nil || st.Size() != 64<<20 {
		t.Fatalf("output %v, %v", st, err)
	}
	evs := events(t, errOut.String())
	for _, msg := range []string{"convert.start", "convert.done"} {
		if hasEvent(evs, msg) == nil {
			t.Errorf("no %s event", msg)
		}
	}

	t.Run("not qcow2", func(t *testing.T) {
		raw := filepath.Join(t.TempDir(), "image.raw")
		if err := os.WriteFile(raw, bytes.Repeat([]byte{1}, 4096), 0o600); err != nil {
			t.Fatal(err)
		}
		target := filepath.Join(t.TempDir(), "disk.raw")
		var out, errOut bytes.Buffer
		code := run(context.Background(), []string{"convert", "-in", raw, "-out", target, "-size", "1048576"}, &out, &errOut, deps{})
		if code != exitFailure {
			t.Fatalf("exit code %d", code)
		}
		e := hasEvent(events(t, errOut.String()), "convert.failed")
		if e == nil || !strings.Contains(e["error"].(string), "not a qcow2 image") {
			t.Fatalf("no convert.failed event naming the format in %q", errOut.String())
		}
		if out.Len() != 0 {
			t.Fatalf("stdout %q", out.String())
		}
		if _, err := os.Stat(target); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("output exists: %v", err)
		}
	})
	t.Run("existing output", func(t *testing.T) {
		var out, errOut bytes.Buffer
		if code := run(context.Background(), args, &out, &errOut, deps{}); code != exitFailure {
			t.Fatalf("exit code %d", code)
		}
	})
}

// seedFixture returns deps with fixture pins and the paths of a seed command.
func seedFixture(t *testing.T) (deps, map[string]string) {
	t.Helper()
	templates, err := filepath.Abs("../../templates")
	if err != nil {
		t.Fatal(err)
	}
	unit, err := filepath.Abs("../../../guest/linux/packaging/aviary-guest.service")
	if err != nil {
		t.Fatal(err)
	}
	guest := filepath.Join(t.TempDir(), "aviary-guest-linux-arm64")
	if err := os.WriteFile(guest, bytes.Repeat([]byte("guest "), 1000), 0o755); err != nil {
		t.Fatal(err)
	}
	d := deps{pins: seed.Pins{
		Node:              seed.Pinned().Node,
		Chromium:          seed.Pinned().Chromium,
		ChromeDevtoolsMCP: seed.Pinned().ChromeDevtoolsMCP,
		ClaudeCode: seed.ClaudeCode{
			Version:      "0.0.1",
			BinaryURL:    "https://claude-fixture.example/releases/0.0.1/linux-arm64/claude",
			BinarySHA256: strings.Repeat("cd", 32),
		},
		Codex: seed.AgentPin{
			Version:    "0.0.3",
			URL:        "https://codex-fixture.example/rust-v0.0.3/codex-fixture-member.tar.gz",
			SHA256:     strings.Repeat("ef", 32),
			Member:     "codex-fixture-member",
			BinaryPath: seed.CodexBinaryPath,
			Host: seed.AgentFile{
				URL:        "https://codex-fixture.example/rust-v0.0.3/codex-fixture-host.tar.gz",
				SHA256:     strings.Repeat("ab", 32),
				Member:     "codex-fixture-host",
				BinaryPath: seed.CodexHostBinaryPath,
			},
		},
	}}
	return d, map[string]string{
		"templates": templates, "guest": guest, "unit": unit, "image-id": "base_01FIXTURE",
		"instance-id": "build_01FIXTURE", "agent": "claude-code", "agent-version": "0.0.1",
		"out": filepath.Join(t.TempDir(), "seed.iso"),
	}
}

func seedCommand(flags map[string]string) []string {
	args := []string{"seed"}
	for _, k := range []string{"templates", "guest", "unit", "image-id", "instance-id", "agent", "agent-version", "out"} {
		args = append(args, "-"+k, flags[k])
	}
	return args
}

func TestSeedCommand(t *testing.T) {
	d, flags := seedFixture(t)
	var out, errOut bytes.Buffer
	if code := run(context.Background(), seedCommand(flags), &out, &errOut, d); code != exitOK {
		t.Fatalf("exit code %d, stderr %s", code, errOut.String())
	}
	var res seedResult
	if err := json.Unmarshal(out.Bytes(), &res); err != nil {
		t.Fatalf("stdout %q: %v", out.String(), err)
	}
	want := []string{"aviary-guest", "meta-data", "user-data"}
	if res.Path != flags["out"] || res.Label != "cidata" || strings.Join(res.Files, ",") != strings.Join(want, ",") {
		t.Fatalf("result %+v", res)
	}
	f, err := os.Open(flags["out"])
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	c, err := seed.ReadISO(f)
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range c.Files {
		if file.LinuxName != "user-data" {
			continue
		}
		data := make([]byte, file.Bytes)
		if _, err := f.ReadAt(data, file.Offset); err != nil {
			t.Fatal(err)
		}
		for _, s := range []string{"base_01FIXTURE", "pinned='0.0.1'", seed.NodeTarballURL, "ExecStart=/usr/local/libexec/aviary-guest"} {
			if !bytes.Contains(data, []byte(s)) {
				t.Errorf("user-data has no %q", s)
			}
		}
	}
	evs := events(t, errOut.String())
	for _, msg := range []string{"seed.start", "seed.done"} {
		if hasEvent(evs, msg) == nil {
			t.Errorf("no %s event", msg)
		}
	}
}

// TestSeedCommandCodex renders a Codex seed: it holds the Codex install script and no file
// of Claude Code.
func TestSeedCommandCodex(t *testing.T) {
	d, flags := seedFixture(t)
	flags["agent"], flags["agent-version"] = "codex", "0.0.3"
	var out, errOut bytes.Buffer
	if code := run(context.Background(), seedCommand(flags), &out, &errOut, d); code != exitOK {
		t.Fatalf("exit code %d, stderr %s", code, errOut.String())
	}
	f, err := os.Open(flags["out"])
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	c, err := seed.ReadISO(f)
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, file := range c.Files {
		if file.LinuxName != "user-data" {
			continue
		}
		found = true
		data := make([]byte, file.Bytes)
		if _, err := f.ReadAt(data, file.Offset); err != nil {
			t.Fatal(err)
		}
		for _, s := range []string{seed.CodexInstallScript, "pinned='0.0.3'", d.pins.Codex.URL} {
			if !bytes.Contains(data, []byte(s)) {
				t.Errorf("user-data has no %q", s)
			}
		}
		for _, s := range []string{seed.ClaudeInstallScript, "managed-settings", "claude-fixture"} {
			if bytes.Contains(data, []byte(s)) {
				t.Errorf("a Codex seed holds %q", s)
			}
		}
	}
	if !found {
		t.Fatal("no user-data on the seed")
	}
}

func TestSeedRefusals(t *testing.T) {
	cases := map[string]struct {
		change func(d *deps, flags map[string]string)
		text   string
	}{
		"product pins before B2":  {func(d *deps, f map[string]string) { d.pins = seed.Pinned() }, "no Claude Code pin"},
		"another agent version":   {func(d *deps, f map[string]string) { f["agent-version"] = "0.0.2" }, "differs"},
		"the placeholder version": {func(d *deps, f map[string]string) { f["agent-version"] = "<pinned>" }, "differs"},
		"an unknown agent":        {func(d *deps, f map[string]string) { f["agent"] = "droid" }, "no pin for this agent"},
		"codex with the Claude version": {func(d *deps, f map[string]string) {
			f["agent"] = "codex"
		}, "differs"},
		"codex unpinned": {func(d *deps, f map[string]string) {
			f["agent"], f["agent-version"], d.pins.Codex = "codex", "0.0.3", seed.AgentPin{}
		}, "no Codex pin"},
		"missing guest": {func(d *deps, f map[string]string) { f["guest"] = "/no/such/guest" }, "no such file"},
		"missing unit":  {func(d *deps, f map[string]string) { f["unit"] = "/no/such/unit" }, "unit file"},
		"bad image id":  {func(d *deps, f map[string]string) { f["image-id"] = "base 1" }, "ImageID"},
		"no templates":  {func(d *deps, f map[string]string) { f["templates"] = "/no/such/templates" }, "templates"},
	}
	if seed.ClaudeCodeVersion != "" {
		delete(cases, "product pins before B2")
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			d, flags := seedFixture(t)
			c.change(&d, flags)
			var out, errOut bytes.Buffer
			if code := run(context.Background(), seedCommand(flags), &out, &errOut, d); code != exitFailure {
				t.Fatalf("exit code %d, stderr %s", code, errOut.String())
			}
			e := hasEvent(events(t, errOut.String()), "seed.failed")
			if e == nil || !strings.Contains(e["error"].(string), c.text) {
				t.Fatalf("no seed.failed event with %q in %q", c.text, errOut.String())
			}
			if out.Len() != 0 {
				t.Fatalf("stdout %q", out.String())
			}
			for _, p := range []string{flags["out"], flags["out"] + seed.ISOPartialSuffix} {
				if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
					t.Fatalf("%s exists: %v", p, err)
				}
			}
		})
	}
	t.Run("existing output", func(t *testing.T) {
		d, flags := seedFixture(t)
		if err := os.WriteFile(flags["out"], []byte("keep"), 0o600); err != nil {
			t.Fatal(err)
		}
		var out, errOut bytes.Buffer
		if code := run(context.Background(), seedCommand(flags), &out, &errOut, d); code != exitFailure {
			t.Fatalf("exit code %d", code)
		}
		if b, _ := os.ReadFile(flags["out"]); string(b) != "keep" {
			t.Fatal("the existing output changed")
		}
	})
}

func TestFetchWithoutVerifierExitsNonZero(t *testing.T) {
	d, _, hits := fixtureServer(t)
	d.verifier = nil
	dir := filepath.Join(t.TempDir(), "dl")
	var out, errOut bytes.Buffer
	code := run(context.Background(), []string{"fetch", "-dir", dir}, &out, &errOut, d)
	if code != exitFailure {
		t.Fatalf("exit code %d, want %d", code, exitFailure)
	}
	e := hasEvent(events(t, errOut.String()), "fetch.failed")
	if e == nil || !strings.Contains(e["error"].(string), "no signature verifier") || e["verified"] != false {
		t.Fatalf("no fetch.failed event naming the missing verifier in %q", errOut.String())
	}
	if hits.Load() != 0 {
		t.Fatalf("%d requests without a verifier", hits.Load())
	}
	if out.Len() != 0 {
		t.Fatalf("stdout %q, want nothing", out.String())
	}
	if _, err := os.Stat(filepath.Join(dir, fetch.MarkerName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker exists: %v", err)
	}
}

func TestFetchWithVerifier(t *testing.T) {
	d, image, _ := fixtureServer(t)
	dir := filepath.Join(t.TempDir(), "dl")
	var out, errOut bytes.Buffer
	if code := run(context.Background(), []string{"fetch", "-dir", dir}, &out, &errOut, d); code != exitOK {
		t.Fatalf("exit code %d, stderr %s", code, errOut.String())
	}
	var m fetch.Marker
	if err := json.Unmarshal(out.Bytes(), &m); err != nil {
		t.Fatalf("stdout is not a marker: %v: %q", err, out.String())
	}
	d256 := sha256.Sum256(image)
	if m.SHA256 != hex.EncodeToString(d256[:]) || m.ImagePath != filepath.Join(dir, "fixture.img") {
		t.Fatalf("marker %+v", m)
	}
	evs := events(t, errOut.String())
	for _, msg := range []string{"fetch.start", "fetch.signature", "fetch.checksum", "fetch.verified"} {
		if hasEvent(evs, msg) == nil {
			t.Errorf("no %s event", msg)
		}
	}
}
