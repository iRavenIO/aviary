package disk

import (
	"context"
	"errors"
	"strings"
	"testing"
)

type step struct {
	out string
	err error
}

type fakeRunner struct {
	answers map[string]step
	calls   []string
}

func (f *fakeRunner) Run(_ context.Context, name string, args ...string) ([]byte, error) {
	line := strings.Join(append([]string{name}, args...), " ")
	f.calls = append(f.calls, line)
	a, ok := f.answers[name]
	if !ok {
		return nil, errors.New("unexpected command " + line)
	}
	return []byte(a.out), a.err
}

func TestGrowExt4(t *testing.T) {
	r := &fakeRunner{answers: map[string]step{
		"findmnt":   {out: "/dev/vda1 ext4\n"},
		"growpart":  {out: "CHANGED: partition=1 start=2048 old: size=1 end=2 new: size=3 end=4\n"},
		"resize2fs": {},
	}}
	res, err := Grow(context.Background(), r)
	if err != nil {
		t.Fatal(err)
	}
	if !res.Grown || !res.Resized || res.ParentDisk != "/dev/vda" || res.Partition != 1 {
		t.Fatalf("%+v", res)
	}
	want := []string{"findmnt -n -o SOURCE,FSTYPE /", "growpart /dev/vda 1", "resize2fs /dev/vda1"}
	if strings.Join(r.calls, "|") != strings.Join(want, "|") {
		t.Fatalf("calls %v", r.calls)
	}
}

func TestGrowDiskNotLarger(t *testing.T) {
	r := &fakeRunner{answers: map[string]step{
		"findmnt":   {out: "/dev/vda1 ext4\n"},
		"growpart":  {out: "NOCHANGE: partition 1 is size 100. it cannot be grown\n", err: &ExitError{Code: 1}},
		"resize2fs": {},
	}}
	res, err := Grow(context.Background(), r)
	if err != nil {
		t.Fatal(err)
	}
	if res.Grown || !res.Resized {
		t.Fatalf("%+v", res)
	}
}

func TestGrowNoChangeInErrorOutput(t *testing.T) {
	r := &fakeRunner{answers: map[string]step{
		"findmnt":   {out: "/dev/vda1 ext4"},
		"growpart":  {err: &ExitError{Code: 1, Output: "NOCHANGE: nothing"}},
		"resize2fs": {},
	}}
	if _, err := Grow(context.Background(), r); err != nil {
		t.Fatal(err)
	}
}

func TestGrowRealGrowpartFailure(t *testing.T) {
	r := &fakeRunner{answers: map[string]step{
		"findmnt":  {out: "/dev/vda1 ext4"},
		"growpart": {out: "FAILED: no space", err: &ExitError{Code: 2, Output: "FAILED: no space"}},
	}}
	if _, err := Grow(context.Background(), r); err == nil {
		t.Fatal("want an error")
	}
	for _, c := range r.calls {
		if strings.HasPrefix(c, "resize2fs") {
			t.Fatal("resize2fs ran after a failed growpart")
		}
	}
}

func TestGrowXfs(t *testing.T) {
	r := &fakeRunner{answers: map[string]step{
		"findmnt":    {out: "/dev/vda2 xfs"},
		"growpart":   {out: "CHANGED"},
		"xfs_growfs": {},
	}}
	if _, err := Grow(context.Background(), r); err != nil {
		t.Fatal(err)
	}
	if r.calls[len(r.calls)-1] != "xfs_growfs /" {
		t.Fatalf("calls %v", r.calls)
	}
}

func TestGrowUnsupported(t *testing.T) {
	for _, out := range []string{"/dev/mapper/vg-root ext4", "/dev/vda1 btrfs", "overlay overlay", "garbage"} {
		r := &fakeRunner{answers: map[string]step{
			"findmnt":  {out: out},
			"growpart": {out: "CHANGED"},
		}}
		if _, err := Grow(context.Background(), r); err == nil {
			t.Errorf("%q accepted", out)
		}
	}
}

func TestSplitPartition(t *testing.T) {
	cases := map[string]struct {
		disk string
		n    int
	}{
		"/dev/vda1":      {"/dev/vda", 1},
		"/dev/vdb12":     {"/dev/vdb", 12},
		"/dev/nvme0n1p3": {"/dev/nvme0n1", 3},
		"/dev/mmcblk0p2": {"/dev/mmcblk0", 2},
	}
	for in, want := range cases {
		d, n, err := splitPartition(in)
		if err != nil || d != want.disk || n != want.n {
			t.Errorf("%s: %s %d %v", in, d, n, err)
		}
	}
}
