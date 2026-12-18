package proto

import (
	"reflect"
	"strings"
	"testing"
)

// Guest protocol 12 (desktop SSH plan, D1): ssh in configureRun.

const sshTestKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample aviary"

func sshRun(key string) ConfigureRun {
	return runWith(func(r *ConfigureRun) { r.SSH = &SSHConfig{AuthorizedKey: key} })
}

func TestConfigureRunWithSSHRoundTrip(t *testing.T) {
	run := sshRun(sshTestKey)
	out, err := Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(out), `"ssh":{"authorizedKey":`) {
		t.Fatalf("wire: %s", out)
	}
	back, err := DecodeHostControl(out)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(back, HostControl(run)) {
		t.Fatalf("%#v decodes back as %#v", run, back)
	}
	// No ssh: nothing on the wire, as before protocol 12.
	if out, err := Marshal(baseConfigureRun()); err != nil || strings.Contains(string(out), "ssh") {
		t.Fatalf("run without ssh: %s, %v", out, err)
	}
}

// Negative: every bad key is refused by Validate, by Marshal and by the
// decoder, so the guest never writes it to authorized_keys.
func TestSSHKeyRefusals(t *testing.T) {
	bad := map[string]string{
		"empty":         "",
		"rsa":           "ssh-rsa AAAAB3NzaC1yc2E x",
		"prefix only":   "ssh-ed25519 ",
		"line break":    sshTestKey + "\nssh-ed25519 AAAA other",
		"carriage":      sshTestKey + "\r",
		"with options":  `command="/bin/sh" ` + sshTestKey,
		"nul":           "ssh-ed25519 AAAA\x00x",
		"escape":        "ssh-ed25519 AAAA\x1bx",
		"delete":        "ssh-ed25519 AAAA\x7fx",
		"too long":      "ssh-ed25519 " + strings.Repeat("A", MaxSSHKeyBytes),
		"not UTF-8":     "ssh-ed25519 \xff\xfe",
		"leading space": " " + sshTestKey,
	}
	for name, key := range bad {
		run := sshRun(key)
		if err := run.Validate(); err == nil {
			t.Errorf("%s: Validate accepted it", name)
		}
		if _, err := Marshal(run); err == nil {
			t.Errorf("%s: Marshal accepted it", name)
		}
	}
	// A key with a line break inside, on the wire as JSON.
	out, err := Marshal(sshRun(sshTestKey))
	if err != nil {
		t.Fatal(err)
	}
	wire := strings.Replace(string(out), "Example aviary", `Example\naviary`, 1)
	if _, err := DecodeHostControl([]byte(wire)); err == nil {
		t.Error("the decoder accepted a key with a line break")
	}
	// An extra member in ssh, and an empty ssh object.
	extra := strings.Replace(string(out), `"authorizedKey"`, `"x":1,"authorizedKey"`, 1)
	if _, err := DecodeHostControl([]byte(extra)); err == nil {
		t.Error("the decoder accepted an unknown member of ssh")
	}
	if _, err := DecodeHostControl([]byte(strings.Replace(string(out), `"ssh":{`, `"ssh":{"authorizedKey":"`+sshTestKey+`"},"sshX":{`, 1))); err == nil {
		t.Error("the decoder accepted an unknown member")
	}
}

func TestSSHKeyAtTheLimit(t *testing.T) {
	key := SSHKeyPrefix + strings.Repeat("A", MaxSSHKeyBytes-len(SSHKeyPrefix))
	if err := sshRun(key).Validate(); err != nil {
		t.Fatalf("a key of %d bytes: %v", len(key), err)
	}
}
