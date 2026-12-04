package run

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// volumeHost is a fakeHost that can also bind further folders read-only
// (ruling L5). The share's volumes/<n> folders are real folders under base.
type volumeHost struct {
	*fakeHost
	failAt string // the mount path whose read-only bind fails
}

func (h *volumeHost) BindReadOnly(source, target string) error {
	if target == h.failAt {
		h.record("bindro-failed %s %s", source, target)
		return errors.New("remount refused")
	}
	h.record("bindro %s %s", source, target)
	return nil
}

func (h *volumeHost) MakeMountPoint(p string) error {
	h.record("mkmountpoint %s", p)
	return nil
}

func (h *volumeHost) Unmount(target string) error {
	h.record("unmount %s", target)
	return nil
}

func newVolumeHost(t *testing.T, n int) *volumeHost {
	t.Helper()
	base := t.TempDir()
	for i := 1; i <= n; i++ {
		mkdirs(t, base, filepath.Join(ShareMount, "volumes", string(rune('0'+i))))
	}
	return &volumeHost{fakeHost: &fakeHost{base: base}}
}

func withVolumes(home string, vs ...proto.Volume) proto.ConfigureRun {
	m := testConfigure(home)
	m.Volumes = vs
	return m
}

func TestConfigureBindsVolumesReadOnlyAfterTheWorkspace(t *testing.T) {
	h := newVolumeHost(t, 2)
	m := withVolumes(t.TempDir(),
		proto.Volume{Subpath: "volumes/1", MountPath: "/Users/dev/lib"},
		proto.Volume{Subpath: "volumes/2", MountPath: "/Volumes/data/ref"})
	if err := configure(h, m, nolog); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"mkdirall /mnt/share 0755",
		"mount share /mnt/share virtiofs nosuid,nodev",
		"mkdirall /Users/dev/proj 0755",
		"bind /mnt/share/workspace /Users/dev/proj",
		"mkmountpoint /Users/dev/lib",
		"bindro /mnt/share/volumes/1 /Users/dev/lib",
		"mkmountpoint /Volumes/data/ref",
		"bindro /mnt/share/volumes/2 /Volumes/data/ref",
		// Review M1: last, the share's own copy is made read-only too.
		"bindro /mnt/share/volumes /mnt/share/volumes",
	}
	if got := h.log(); !reflect.DeepEqual(got, want) {
		t.Fatalf("calls\n%q\nwant\n%q", got, want)
	}
}

// A failed bind takes off the volumes bound before it: nothing is half done.
func TestConfigureVolumeFailureUndoesTheEarlierOnes(t *testing.T) {
	h := newVolumeHost(t, 2)
	h.failAt = "/Volumes/data/ref"
	m := withVolumes(t.TempDir(),
		proto.Volume{Subpath: "volumes/1", MountPath: "/Users/dev/lib"},
		proto.Volume{Subpath: "volumes/2", MountPath: "/Volumes/data/ref"})
	err := configure(h, m, nolog)
	if err == nil || !strings.Contains(err.Error(), "/Volumes/data/ref") {
		t.Fatalf("error %v", err)
	}
	log := h.log()
	if last := log[len(log)-1]; last != "unmount /Users/dev/lib" {
		t.Fatalf("calls %q", log)
	}
}

func TestConfigureVolumeSourceMustBeAFolder(t *testing.T) {
	h := newVolumeHost(t, 0)
	// volumes/1 is a link in the share: never bound.
	mkdirs(t, h.base, filepath.Join(ShareMount, "volumes"), "elsewhere")
	if err := os.Symlink(filepath.Join(h.base, "elsewhere"), filepath.Join(h.base, ShareMount, "volumes", "1")); err != nil {
		t.Fatal(err)
	}
	m := withVolumes(t.TempDir(), proto.Volume{Subpath: "volumes/1", MountPath: "/Users/dev/lib"})
	if err := configure(h, m, nolog); err == nil {
		t.Fatal("a link was bound")
	}
	for _, c := range h.log() {
		if strings.HasPrefix(c, "bindro") {
			t.Fatalf("bound: %q", h.log())
		}
	}
}

// The guest checks each mount path again where the mounts are made, even for
// a message that did not pass Validate (hostile input).
func TestConfigureRefusesHostileVolumes(t *testing.T) {
	home := t.TempDir()
	cases := map[string][]proto.Volume{
		"under usr":        {{Subpath: "volumes/1", MountPath: "/usr/local/x"}},
		"inside workspace": {{Subpath: "volumes/1", MountPath: "/Users/dev/proj/x"}},
		"holds workspace":  {{Subpath: "volumes/1", MountPath: "/Users"}},
		"the share":        {{Subpath: "volumes/1", MountPath: "/mnt/share/workspace"}},
		"the home":         {{Subpath: "volumes/1", MountPath: home + "/x"}},
		"root":             {{Subpath: "volumes/1", MountPath: "/"}},
		"tmp":              {{Subpath: "volumes/1", MountPath: "/tmp/x"}},
		"var run":          {{Subpath: "volumes/1", MountPath: "/var/run/x"}},
		"opt":              {{Subpath: "volumes/1", MountPath: "/opt"}},
		"unclean usr":      {{Subpath: "volumes/1", MountPath: "/x/../usr/y"}},
		"escape":           {{Subpath: "volumes/../workspace", MountPath: "/Users/x"}},
		"duplicate": {
			{Subpath: "volumes/1", MountPath: "/Users/x/a"},
			{Subpath: "volumes/2", MountPath: "/Users/x/a"},
		},
	}
	for what, vs := range cases {
		h := newVolumeHost(t, 2)
		if err := bindVolumes(h, withVolumes(home, vs...)); err == nil {
			t.Errorf("%s: accepted", what)
		}
		for _, c := range h.log() {
			if strings.HasPrefix(c, "bindro") || strings.HasPrefix(c, "mk") {
				t.Errorf("%s: %q", what, h.log())
			}
		}
	}
}

func TestConfigureWithoutVolumeBinderRefusesVolumes(t *testing.T) {
	h := &fakeHost{base: t.TempDir()}
	m := withVolumes(t.TempDir(), proto.Volume{Subpath: "volumes/1", MountPath: "/Users/dev/lib"})
	if err := configure(h, m, nolog); err == nil {
		t.Fatal("accepted")
	}
}

// Review M1: a failure to make the share's volumes folder read-only takes off
// every volume bound before it.
func TestConfigureVolumesFolderBindFailureUndoesAll(t *testing.T) {
	h := newVolumeHost(t, 2)
	h.failAt = "/mnt/share/volumes"
	m := withVolumes(t.TempDir(),
		proto.Volume{Subpath: "volumes/1", MountPath: "/Users/dev/lib"},
		proto.Volume{Subpath: "volumes/2", MountPath: "/Volumes/data/ref"})
	if err := configure(h, m, nolog); err == nil {
		t.Fatal("accepted")
	}
	log := h.log()
	want := []string{"unmount /Volumes/data/ref", "unmount /Users/dev/lib"}
	if got := log[len(log)-2:]; !reflect.DeepEqual(got, want) {
		t.Fatalf("calls %q", log)
	}
}

// The roots refused for further folders only do not change the workspace's
// own rule: a project at /tmp, /opt or /var stays allowed.
func TestWorkspaceMountRuleUnchangedByVolumeRoots(t *testing.T) {
	for _, p := range []string{"/tmp/proj", "/opt/proj", "/var/folders/proj", "/Users/dev/proj"} {
		if err := checkMountPath(p, "/home/agent"); err != nil {
			t.Errorf("%s refused: %v", p, err)
		}
	}
	for _, p := range []string{"/usr/x", "/x/../etc", "/mnt/share/", "/home/agent/x"} {
		if err := checkMountPath(p, "/home/agent"); err == nil {
			t.Errorf("%s accepted", p)
		}
	}
}

// The mount point of a further folder is made with no link followed.
func TestMakeFoldersBeneathRefusesALink(t *testing.T) {
	root := t.TempDir()
	if err := os.Mkdir(filepath.Join(root, "real"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, "real"), filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	if f, err := makeFoldersBeneath(root, "link/a/b"); err == nil {
		_ = f.Close()
		t.Fatal("a link was followed")
	}
	if _, err := os.Lstat(filepath.Join(root, "real", "a")); err == nil {
		t.Fatal("a folder was made through the link")
	}
	f, err := makeFoldersBeneath(root, "x/y/z")
	if err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
	if st, err := os.Lstat(filepath.Join(root, "x", "y", "z")); err != nil || !st.IsDir() {
		t.Fatalf("not made: %v", err)
	}
}
