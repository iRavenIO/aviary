package proto

import (
	"reflect"
	"strings"
	"testing"
)

// Guest protocol 14: containersOff in configureRun.

func TestConfigureRunContainersOffRoundTrip(t *testing.T) {
	run := runWith(func(r *ConfigureRun) { r.ContainersOff = true })
	out, err := Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(out), `"containersOff":true`) {
		t.Fatalf("wire: %s", out)
	}
	back, err := DecodeHostControl(out)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(back, HostControl(run)) {
		t.Fatalf("%#v decodes back as %#v", run, back)
	}
}

// Absent (an older daemon) means containers on, and on is not on the wire.
func TestConfigureRunContainersOffAbsentMeansOn(t *testing.T) {
	out, err := Marshal(baseConfigureRun())
	if err != nil || strings.Contains(string(out), "containersOff") {
		t.Fatalf("run with containers on: %s, %v", out, err)
	}
	back, err := DecodeHostControl(out)
	if err != nil {
		t.Fatal(err)
	}
	if back.(ConfigureRun).ContainersOff {
		t.Fatal("containersOff set without the field")
	}
}

// Negative: false or a value of another kind is refused, so each meaning has
// one form on the wire.
func TestConfigureRunContainersOffRefusals(t *testing.T) {
	out, err := Marshal(baseConfigureRun())
	if err != nil {
		t.Fatal(err)
	}
	for _, v := range []string{`false`, `"true"`, `1`, `null`} {
		bad := strings.Replace(string(out), `{`, `{"containersOff":`+v+`,`, 1)
		if _, err := DecodeHostControl([]byte(bad)); err == nil {
			t.Fatalf("containersOff %s was accepted", v)
		}
	}
}
