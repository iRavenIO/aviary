package rosetta

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type fakeRunner struct {
	calls []string
	err   map[string]error
}

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	line := strings.Join(append([]string{name}, args...), " ")
	f.calls = append(f.calls, line)
	for prefix, err := range f.err {
		if strings.HasPrefix(line, prefix) {
			return nil, err
		}
	}
	return nil, nil
}

func write(t *testing.T, root, p, content string) {
	t.Helper()
	full := filepath.Join(root, p)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

// withDevice makes a root that looks like a guest with the rosetta device.
func withDevice(t *testing.T) string {
	root := t.TempDir()
	write(t, root, "/sys/bus/virtio/drivers/virtiofs/virtio3/tag", "rosetta\x00\x00\x00")
	write(t, root, Interpreter, "runtime")
	write(t, root, binfmtDir+"/register", "")
	return root
}

func TestWithoutDeviceDoesNothing(t *testing.T) {
	root := t.TempDir()
	// A device with another tag does not count.
	write(t, root, "/sys/bus/virtio/drivers/virtiofs/virtio1/tag", "share\n")
	r := &fakeRunner{}
	res, err := (&Setup{Root: root, Runner: r}).Run(context.Background())
	if err != nil || res.Present || len(r.calls) != 0 {
		t.Fatalf("%+v %v %v", res, err, r.calls)
	}
	if _, err := os.Stat(filepath.Join(root, "media")); err == nil {
		t.Fatal("a folder was made without the device")
	}
}

func TestMountsReadOnlyAndRegisters(t *testing.T) {
	root := withDevice(t)
	r := &fakeRunner{}
	res, err := (&Setup{Root: root, Runner: r}).Run(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !res.Present || !res.Mounted || !res.Registered {
		t.Fatalf("%+v", res)
	}
	if len(r.calls) != 1 || r.calls[0] != "mount -t virtiofs -o ro rosetta /media/rosetta" {
		t.Fatalf("calls %v", r.calls)
	}
	b, err := os.ReadFile(filepath.Join(root, binfmtDir, "register"))
	if err != nil {
		t.Fatal(err)
	}
	got := string(b)
	if !strings.HasPrefix(got, ":rosetta:M::") || !strings.Contains(got, ":/media/rosetta/rosetta:CF") {
		t.Fatalf("register line %q", got)
	}
	if strings.Count(got, ":") != 7 {
		t.Fatalf("register line has the wrong number of fields: %q", got)
	}
}

func TestMountsBinfmtMiscWhenMissing(t *testing.T) {
	root := withDevice(t)
	if err := os.Remove(filepath.Join(root, binfmtDir, "register")); err != nil {
		t.Fatal(err)
	}
	r := &fakeRunner{}
	// The fake mount does not create the register file, so the write makes it.
	if err := os.MkdirAll(filepath.Join(root, binfmtDir), 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := (&Setup{Root: root, Runner: r}).Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(r.calls) != 2 || !strings.HasPrefix(r.calls[1], "mount -t binfmt_misc") {
		t.Fatalf("calls %v", r.calls)
	}
}

func TestAlreadyRegisteredIsNotWrittenAgain(t *testing.T) {
	root := withDevice(t)
	write(t, root, binfmtDir+"/rosetta", "enabled")
	res, err := (&Setup{Root: root, Runner: &fakeRunner{}}).Run(context.Background())
	if err != nil || !res.Registered {
		t.Fatalf("%+v %v", res, err)
	}
	b, _ := os.ReadFile(filepath.Join(root, binfmtDir, "register"))
	if len(b) != 0 {
		t.Fatalf("the register file was written: %q", b)
	}
}

func TestMountFailure(t *testing.T) {
	root := withDevice(t)
	r := &fakeRunner{err: map[string]error{"mount -t virtiofs": errors.New("denied")}}
	res, err := (&Setup{Root: root, Runner: r}).Run(context.Background())
	if err == nil || res.Mounted || res.Registered {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestMissingRuntimeInShare(t *testing.T) {
	root := withDevice(t)
	if err := os.Remove(filepath.Join(root, Interpreter)); err != nil {
		t.Fatal(err)
	}
	res, err := (&Setup{Root: root, Runner: &fakeRunner{}}).Run(context.Background())
	if err == nil || res.Registered {
		t.Fatalf("%+v %v", res, err)
	}
}

// untagged makes a root that looks like a guest on a kernel older than 6.9:
// the device is there, its tag is not listed.
func untagged(t *testing.T) string {
	root := t.TempDir()
	write(t, root, "/sys/bus/virtio/drivers/virtiofs/virtio3/modalias", "virtio:d0000001Av00001AF4")
	write(t, root, binfmtDir+"/register", "")
	return root
}

func TestUntaggedDeviceIsTriedByMount(t *testing.T) {
	root := untagged(t)
	write(t, root, Interpreter, "runtime")
	r := &fakeRunner{}
	res, err := (&Setup{Root: root, Runner: r}).Run(context.Background())
	if err != nil || !res.Present || !res.Mounted || !res.Registered {
		t.Fatalf("%+v %v", res, err)
	}
	if len(r.calls) != 1 || r.calls[0] != "mount -t virtiofs -o ro rosetta /media/rosetta" {
		t.Fatalf("calls %v", r.calls)
	}
}

func TestUntaggedDeviceThatIsAnotherShareIsNoError(t *testing.T) {
	root := untagged(t)
	r := &fakeRunner{err: map[string]error{"mount -t virtiofs": errors.New("tag <rosetta> not found")}}
	res, err := (&Setup{Root: root, Runner: r}).Run(context.Background())
	if err != nil || res.Present || res.Mounted || res.Registered {
		t.Fatalf("%+v %v", res, err)
	}
	if _, err := os.Stat(filepath.Join(root, "media/rosetta")); err == nil {
		t.Fatal("the mount point was left behind")
	}
}

// Two devices with no readable tag are the workspace and Rosetta, so a mount
// that fails is a fault and not another share.
func TestUntaggedPairThatDoesNotMountIsAnError(t *testing.T) {
	root := untagged(t)
	if err := os.MkdirAll(filepath.Join(root, "/sys/bus/virtio/drivers/virtiofs/virtio9"), 0o755); err != nil {
		t.Fatal(err)
	}
	r := &fakeRunner{err: map[string]error{"mount -t virtiofs": errors.New("no")}}
	res, err := (&Setup{Root: root, Runner: r}).Run(context.Background())
	if err == nil || res.Registered {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestPresence(t *testing.T) {
	if p := (&Setup{Root: t.TempDir()}).Presence(); p != Absent {
		t.Fatalf("empty root: %v", p)
	}
	if p := (&Setup{Root: withDevice(t)}).Presence(); p != Tagged {
		t.Fatalf("tagged: %v", p)
	}
	if p := (&Setup{Root: untagged(t)}).Presence(); p != Untagged {
		t.Fatalf("untagged: %v", p)
	}
}
