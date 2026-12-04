package proto

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// The further folders of configureRun (ruling L5 of M5 wave 12).

func volumesRun(vs ...Volume) ConfigureRun {
	return runWith(func(m *ConfigureRun) { m.Volumes = vs })
}

func vol(n int, mount string) Volume {
	return Volume{Subpath: VolumeSubpath(n - 1), MountPath: mount}
}

func TestVolumesRoundTrip(t *testing.T) {
	m := volumesRun(vol(1, "/Users/dev/shared/lib"), vol(2, "/Volumes/data/ref"))
	payload, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(payload), `"volumes":[{"mountPath":"/Users/dev/shared/lib","subpath":"volumes/1"}`) {
		t.Errorf("payload %s", payload)
	}
	back, err := DecodeHostControl(payload)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(back, m) {
		t.Errorf("round trip\n%#v\nwant\n%#v", back, m)
	}
}

// A run without further folders sends no volumes field, so a guest of
// protocol 3 still reads the message.
func TestNoVolumesSendsNoField(t *testing.T) {
	payload, err := Marshal(baseConfigureRun())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(payload), "volumes") {
		t.Errorf("payload has volumes: %s", payload)
	}
}

func TestVolumesRefusals(t *testing.T) {
	nine := []Volume{}
	for i := 1; i <= 9; i++ {
		nine = append(nine, vol(i, fmt.Sprintf("/Users/dev/v%d", i)))
	}
	cases := map[string]ConfigureRun{
		"nine entries":               volumesRun(nine...),
		"not absolute":               volumesRun(vol(1, "Users/dev/lib")),
		"dot dot":                    volumesRun(vol(1, "/Users/dev/../etc")),
		"dot":                        volumesRun(vol(1, "/Users/./dev")),
		"trailing slash":             volumesRun(vol(1, "/Users/dev/lib/")),
		"empty":                      volumesRun(vol(1, "")),
		"root":                       volumesRun(vol(1, "/")),
		"inside the workspace":       volumesRun(vol(1, "/Users/dev/projects/demo/sub")),
		"the workspace":              volumesRun(vol(1, "/Users/dev/projects/demo")),
		"holds the workspace":        volumesRun(vol(1, "/Users/dev")),
		"duplicate":                  volumesRun(vol(1, "/Users/x/a"), vol(2, "/Users/x/a")),
		"one inside another":         volumesRun(vol(1, "/Users/x/a"), vol(2, "/Users/x/a/b")),
		"under usr":                  volumesRun(vol(1, "/usr/local/x")),
		"under etc":                  volumesRun(vol(1, "/etc/ssh")),
		"the share":                  volumesRun(vol(1, "/mnt/share/workspace")),
		"holds the share":            volumesRun(vol(1, "/mnt")),
		"guest state":                volumesRun(vol(1, "/var/lib/aviary/x")),
		"the home":                   volumesRun(vol(1, "/home/agent/x")),
		"sub-folder outside volumes": volumesRun(Volume{Subpath: "workspace", MountPath: "/Users/x/a"}),
		"sub-folder dot dot":         volumesRun(Volume{Subpath: "volumes/../workspace", MountPath: "/Users/x/a"}),
		"sub-folder zero":            volumesRun(Volume{Subpath: "volumes/0", MountPath: "/Users/x/a"}),
		"sub-folder leading zero":    volumesRun(Volume{Subpath: "volumes/01", MountPath: "/Users/x/a"}),
		"sub-folder out of order":    volumesRun(vol(2, "/Users/x/a"), vol(1, "/Users/x/b")),
		"sub-folder twice":           volumesRun(vol(1, "/Users/x/a"), vol(1, "/Users/x/b")),
		"sub-folder absolute":        volumesRun(Volume{Subpath: "/volumes/1", MountPath: "/Users/x/a"}),
		"newline":                    volumesRun(vol(1, "/Users/x/a\nb")),
		"nul":                        volumesRun(vol(1, "/Users/x/a\x00b")),
	}
	for what, m := range cases {
		refusedMessage(t, m, what)
	}
	// Eight is the limit itself.
	if err := volumesRun(nine[:8]...).Validate(); err != nil {
		t.Errorf("eight volumes: %v", err)
	}
}

// Hostile wire forms that a Marshal never makes.
func TestVolumesHostileWire(t *testing.T) {
	good, err := Marshal(volumesRun(vol(1, "/Users/x/a")))
	if err != nil {
		t.Fatal(err)
	}
	text := string(good)
	entry := `{"mountPath":"/Users/x/a","subpath":"volumes/1"}`
	if !strings.Contains(text, entry) {
		t.Fatalf("payload %s", text)
	}
	nine := strings.TrimSuffix(strings.Repeat(entry+",", 9), ",")
	for what, wire := range map[string]string{
		"empty list":       strings.Replace(text, "["+entry+"]", "[]", 1),
		"null":             strings.Replace(text, "["+entry+"]", "null", 1),
		"not a list":       strings.Replace(text, "["+entry+"]", `"volumes/1"`, 1),
		"a string entry":   strings.Replace(text, entry, `"/Users/x/a"`, 1),
		"extra field":      strings.Replace(text, entry, `{"mountPath":"/Users/x/a","subpath":"volumes/1","rw":true}`, 1),
		"missing subpath":  strings.Replace(text, entry, `{"mountPath":"/Users/x/a"}`, 1),
		"subpath a number": strings.Replace(text, entry, `{"mountPath":"/Users/x/a","subpath":1}`, 1),
		"dot dot":          strings.Replace(text, entry, `{"mountPath":"/Users/x/../../etc","subpath":"volumes/1"}`, 1),
		"escape":           strings.Replace(text, entry, `{"mountPath":"/Users/x/a","subpath":"volumes/../../etc"}`, 1),
		"nine":             strings.Replace(text, entry, nine, 1),
	} {
		if wire == text {
			t.Fatalf("%s: the replacement did nothing", what)
		}
		if _, err := DecodeHostControl([]byte(wire)); err == nil {
			t.Errorf("%s: decoded %s", what, wire)
		}
	}
}

func TestMountPathRefusal(t *testing.T) {
	for _, p := range []string{"/", "/usr", "/usr/local/x", "/bin", "/mnt", "/var/lib/aviary", "/home/agent", "/home",
		"/tmp", "/tmp/x", "/var", "/var/run/x", "/var/folders/x", "/opt", "/opt/nodejs", "/x/../usr", "/a/./../etc/y"} {
		if MountPathRefusal(p, "/home/agent") == "" {
			t.Errorf("%s not refused", p)
		}
	}
	for _, p := range []string{"/Users/x", "/usrx", "/varx/a", "/optional", "/tmpx", "/Volumes/a"} {
		if why := MountPathRefusal(p, "/home/agent"); why != "" {
			t.Errorf("%s refused: %s", p, why)
		}
	}
	if Overlaps("/a/bc", "/a/b") || !Overlaps("/a/b/c", "/a/b") || !Overlaps("/a/b", "/a/b/c") {
		t.Error("Overlaps is not by whole components")
	}
}
