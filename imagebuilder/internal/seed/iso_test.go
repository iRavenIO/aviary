package seed

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sort"
	"testing"

	"github.com/kdomanski/iso9660"
)

func guestBinary(t *testing.T, content []byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "aviary-guest-linux-arm64")
	if err := os.WriteFile(p, content, 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

// guestContent is larger than one sector, so the file spans sectors.
var guestContent = bytes.Repeat([]byte("\x7fELF fixture guest binary "), 400)

func TestWriteISOHoldsExactlyTheThreeNames(t *testing.T) {
	s := render(t, fixtureValues())
	out := filepath.Join(t.TempDir(), "seed.iso")
	got, err := WriteISO(out, s, guestBinary(t, guestContent))
	if err != nil {
		t.Fatalf("WriteISO: %v", err)
	}
	if _, err := os.Stat(out + ISOPartialSuffix); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the partial file is left: %v", err)
	}

	f, err := os.Open(out)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	c, err := ReadISO(f)
	if err != nil {
		t.Fatal(err)
	}
	if c.Label != "cidata" {
		t.Errorf("label %q", c.Label)
	}
	want := map[string][]byte{
		"aviary-guest": guestContent,
		"meta-data":    s.MetaData,
		"user-data":    s.UserData,
	}
	if len(c.Files) != 3 {
		t.Fatalf("files %+v, want exactly 3", c.Files)
	}
	for _, file := range c.Files {
		content, ok := want[file.LinuxName]
		if !ok {
			t.Errorf("unexpected name %q", file.LinuxName)
			continue
		}
		if file.Identifier != file.LinuxName+";1" {
			t.Errorf("identifier %q for %q", file.Identifier, file.LinuxName)
		}
		data := make([]byte, file.Bytes)
		if _, err := f.ReadAt(data, file.Offset); err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(data, content) {
			t.Errorf("%s holds other bytes", file.LinuxName)
		}
	}
	if len(got.Files) != 3 || got.Label != SeedLabel {
		t.Errorf("WriteISO returned %+v", got)
	}

	// The ISO 9660 package's own reader sees the same label, names and bytes.
	img, err := iso9660.OpenImage(f)
	if err != nil {
		t.Fatal(err)
	}
	label, err := img.Label()
	if err != nil || label != SeedLabel {
		t.Errorf("library label %q, %v", label, err)
	}
	root, err := img.RootDir()
	if err != nil {
		t.Fatal(err)
	}
	children, err := root.GetChildren()
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, ch := range children {
		names = append(names, ch.Name())
		data, err := io.ReadAll(ch.Reader())
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(data, want[ch.Name()]) {
			t.Errorf("library read of %s holds other bytes", ch.Name())
		}
	}
	sort.Strings(names)
	if got, want := names, []string{"aviary-guest", "meta-data", "user-data"}; !equal(got, want) {
		t.Errorf("library names %q, want %q", got, want)
	}
}

func equal(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func TestWriteISORefusals(t *testing.T) {
	s := render(t, fixtureValues())
	guest := guestBinary(t, guestContent)

	t.Run("existing output", func(t *testing.T) {
		out := filepath.Join(t.TempDir(), "seed.iso")
		if err := os.WriteFile(out, []byte("keep"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := WriteISO(out, s, guest); !errors.Is(err, ErrISOExists) {
			t.Fatalf("err = %v", err)
		}
		if b, _ := os.ReadFile(out); string(b) != "keep" {
			t.Fatal("the existing file changed")
		}
	})
	for name, path := range map[string]string{
		"missing guest":  filepath.Join(t.TempDir(), "none"),
		"guest a folder": t.TempDir(),
		"empty guest":    guestBinary(t, nil),
	} {
		t.Run(name, func(t *testing.T) {
			out := filepath.Join(t.TempDir(), "seed.iso")
			if _, err := WriteISO(out, s, path); err == nil {
				t.Fatal("WriteISO succeeded")
			}
			for _, p := range []string{out, out + ISOPartialSuffix} {
				if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("%s exists: %v", p, err)
				}
			}
		})
	}
	t.Run("relative paths", func(t *testing.T) {
		if _, err := WriteISO("seed.iso", s, guest); err == nil {
			t.Fatal("a relative output was accepted")
		}
	})
}

func TestCheckISORefusesOtherNames(t *testing.T) {
	// A plain level 1 writer would store USER_DAT;1, which Linux shows as user_dat.
	if got := LinuxISOName("USER_DAT;1"); got == UserDataName {
		t.Fatal("the name translation is wrong")
	}
	s := render(t, fixtureValues())
	out := filepath.Join(t.TempDir(), "seed.iso")
	if _, err := WriteISO(out, s, guestBinary(t, guestContent)); err != nil {
		t.Fatal(err)
	}
	if _, err := checkISO(out, map[string]int64{"user_dat": 1, "meta-data": 1, "aviary-guest": 1}); !errors.Is(err, ErrISONames) {
		t.Errorf("err = %v, want ErrISONames", err)
	}
	if _, err := checkISO(out, map[string]int64{UserDataName: 1, MetaDataName: int64(len(s.MetaData)), GuestFileName: int64(len(guestContent))}); !errors.Is(err, ErrISONames) {
		t.Errorf("a wrong size: err = %v, want ErrISONames", err)
	}
}

func TestLinuxISOName(t *testing.T) {
	for id, want := range map[string]string{
		"user-data;1":  "user-data",
		"USER-DATA;1":  "user-data",
		"README.TXT;1": "readme.txt",
		"FILE.;1":      "file",
		"A;2":          "a.2",
		"plain":        "plain",
	} {
		if got := LinuxISOName(id); got != want {
			t.Errorf("LinuxISOName(%q) = %q, want %q", id, got, want)
		}
	}
}

func FuzzReadISO(f *testing.F) {
	s := Seed{UserData: []byte("#cloud-config\n"), MetaData: []byte("instance-id: x\n")}
	dir := f.TempDir()
	guest := filepath.Join(dir, "guest")
	if err := os.WriteFile(guest, []byte("guest"), 0o755); err != nil {
		f.Fatal(err)
	}
	out := filepath.Join(dir, "seed.iso")
	if _, err := WriteISO(out, s, guest); err != nil {
		f.Fatal(err)
	}
	b, err := os.ReadFile(out)
	if err != nil {
		f.Fatal(err)
	}
	f.Add(b)
	f.Fuzz(func(t *testing.T, b []byte) {
		_, _ = ReadISO(bytes.NewReader(b))
	})
}
