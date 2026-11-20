package qcow

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// testdata/fixture.qcow2 was made once on the Mac with qemu-img 11.1.1:
//
//	truncate -s 1M fixture.raw
//	yes "aviary qcow2 fixture, first cluster" | head -c 6000 | dd of=fixture.raw conv=notrunc
//	yes "aviary qcow2 fixture, middle" | head -c 65536 | dd of=fixture.raw bs=4096 seek=64 conv=notrunc
//	printf 'aviary qcow2 fixture, last bytes' | dd of=fixture.raw bs=1 seek=1048544 conv=notrunc
//	qemu-img convert -f raw -O qcow2 -c -o cluster_size=4096,compression_type=zlib fixture.raw fixture.qcow2
//
// Its clusters are zlib compressed, as in Ubuntu's cloud images. The SHA-256 values are
// those of fixture.raw, and of fixture.raw grown to 64 MiB with truncate.
//
// APFS allocates every block of a file of 16 MiB or less once it is written, so the sparse
// checks use outputs larger than that.
const (
	fixtureVirtualBytes = 1 << 20
	fixtureRawSHA256    = "ef2fc8dd07ea17171d5fd82725f6dfb9ce59be6c392b6d4bc7aa3adcd1ae77cb"
	fixtureGrownBytes   = 64 << 20
	fixtureGrownSHA256  = "310e2e0929f076248be0c1f74874c84b726004fe4ac8812d89fb0f4a1770ccaa"
)

const clusterBits = 12
const clusterSize = 1 << clusterBits

// testImage is a qcow2 image built by hand in the test, with clusters of 4 KiB.
type testImage struct {
	virtualClusters int
	// data maps a virtual cluster to its content. A nil slice marks a cluster with the zero
	// flag of version 3 and no data.
	data map[int][]byte

	version       uint32
	magic         string
	backing       string
	cryptMethod   uint32
	incompatible  uint64
	autoclear     uint64
	extensionType uint32
}

func newImage() *testImage {
	return &testImage{virtualClusters: 16, data: map[int][]byte{}, version: 3, magic: "QFI\xfb"}
}

func pattern(seed byte) []byte {
	b := make([]byte, clusterSize)
	for i := range b {
		b[i] = seed + byte(i*7)
	}
	return b
}

// bytes lays out: cluster 0 header and extensions, 1 L1 table, 2 L2 table, 3 refcount table,
// 4 and up data clusters.
func (m *testImage) bytes() []byte {
	nData := 0
	for _, d := range m.data {
		if d != nil {
			nData++
		}
	}
	out := make([]byte, (4+nData)*clusterSize)
	be := binary.BigEndian
	h := out[:104]
	copy(h[0:4], m.magic)
	be.PutUint32(h[4:], m.version)
	if m.backing != "" {
		be.PutUint64(h[8:], 512)
		be.PutUint32(h[16:], uint32(len(m.backing)))
		copy(out[512:], m.backing)
	}
	be.PutUint32(h[20:], clusterBits)
	be.PutUint64(h[24:], uint64(m.virtualClusters*clusterSize))
	be.PutUint32(h[32:], m.cryptMethod)
	be.PutUint32(h[36:], 1)              // L1 size
	be.PutUint64(h[40:], 1*clusterSize)  // L1 offset
	be.PutUint64(h[48:], 3*clusterSize)  // refcount table offset
	be.PutUint32(h[56:], 1)              // refcount table clusters
	be.PutUint64(h[72:], m.incompatible) // incompatible features
	be.PutUint64(h[88:], m.autoclear)    // autoclear features
	be.PutUint32(h[96:], 4)              // refcount order
	be.PutUint32(h[100:], 104)           // header length
	ext := out[104:]
	if m.extensionType != 0 {
		be.PutUint32(ext[0:], m.extensionType)
		be.PutUint32(ext[4:], 16)
		copy(ext[8:], "external-data.ra")
		ext = ext[24:]
	}
	be.PutUint32(ext[0:], 0) // end of extensions
	be.PutUint32(ext[4:], 0)

	be.PutUint64(out[clusterSize:], 1<<63|2*clusterSize)
	next := 4
	for v := 0; v < m.virtualClusters; v++ {
		d, ok := m.data[v]
		if !ok {
			continue
		}
		entry := out[2*clusterSize+v*8:]
		if d == nil {
			be.PutUint64(entry, 1) // reads as zeros
			continue
		}
		off := next * clusterSize
		next++
		be.PutUint64(entry, 1<<63|uint64(off))
		copy(out[off:], d)
	}
	return out
}

// raw is the image's virtual content.
func (m *testImage) raw() []byte {
	out := make([]byte, m.virtualClusters*clusterSize)
	for v, d := range m.data {
		copy(out[v*clusterSize:], d)
	}
	return out
}

func standard() *testImage {
	m := newImage()
	m.data[0] = pattern(1)
	m.data[2] = pattern(2)
	m.data[3] = nil                       // zero flag
	m.data[4] = make([]byte, clusterSize) // allocated, all zeros
	m.data[15] = pattern(3)               // the last cluster
	return m
}

func write(t *testing.T, b []byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "in.qcow2")
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func allocatedBytes(t *testing.T, path string) int64 {
	t.Helper()
	st, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return st.Sys().(*syscall.Stat_t).Blocks * 512
}

func fileSHA256(t *testing.T, path string) string {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(h.Sum(nil))
}

func TestConvertHandBuiltImage(t *testing.T) {
	m := standard()
	in := write(t, m.bytes())
	out := filepath.Join(t.TempDir(), "disk.raw")
	size := int64(1 << 20)
	res, err := Convert(context.Background(), in, out, size)
	if err != nil {
		t.Fatalf("Convert: %v", err)
	}
	if res.Path != out || res.Bytes != size || res.VirtualBytes != int64(m.virtualClusters*clusterSize) {
		t.Fatalf("result %+v", res)
	}
	got, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	want := append(m.raw(), make([]byte, int(size)-len(m.raw()))...)
	if !bytes.Equal(got, want) {
		t.Fatal("the RAW bytes differ from the image's content")
	}
	if _, err := os.Stat(out + PartialSuffix); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the partial file is left: %v", err)
	}
}

func TestConvertQemuFixture(t *testing.T) {
	in, err := filepath.Abs(filepath.Join("testdata", "fixture.qcow2"))
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()

	exact := filepath.Join(dir, "exact.raw")
	if _, err := Convert(context.Background(), in, exact, fixtureVirtualBytes); err != nil {
		t.Fatalf("Convert: %v", err)
	}
	if got := fileSHA256(t, exact); got != fixtureRawSHA256 {
		t.Errorf("RAW SHA-256 %s, want %s", got, fixtureRawSHA256)
	}

	grown := filepath.Join(dir, "grown.raw")
	const size = fixtureGrownBytes
	res, err := Convert(context.Background(), in, grown, size)
	if err != nil {
		t.Fatalf("Convert: %v", err)
	}
	if res.VirtualBytes != fixtureVirtualBytes || res.Bytes != size {
		t.Fatalf("result %+v", res)
	}
	st, err := os.Stat(grown)
	if err != nil || st.Size() != size {
		t.Fatalf("size %v, %v", st, err)
	}
	if got := fileSHA256(t, grown); got != fixtureGrownSHA256 {
		t.Errorf("grown RAW SHA-256 %s, want %s", got, fixtureGrownSHA256)
	}
	// About 70 KiB of data in the first MiB of 64 MiB: the rest must be holes.
	if a := allocatedBytes(t, grown); a > 2<<20 {
		t.Errorf("%d bytes allocated of %d: the RAW is not sparse", a, size)
	}
}

func TestHolesStaySparse(t *testing.T) {
	m := newImage()
	m.virtualClusters = 512 // 2 MiB, one L2 table
	m.data[0] = pattern(9)
	m.data[1] = make([]byte, clusterSize) // allocated zeros become a hole
	m.data[2] = nil
	in := write(t, m.bytes())
	out := filepath.Join(t.TempDir(), "disk.raw")
	const size = 64 << 20
	if _, err := Convert(context.Background(), in, out, size); err != nil {
		t.Fatal(err)
	}
	if a := allocatedBytes(t, out); a > 1<<20 {
		t.Errorf("%d bytes allocated for one 4 KiB cluster of data in %d bytes", a, size)
	}
}

func TestRefusals(t *testing.T) {
	cases := map[string]struct {
		change func(*testImage)
		want   error
	}{
		"backing file":                 {func(m *testImage) { m.backing = "base.qcow2" }, ErrBackingFile},
		"absolute backing file":        {func(m *testImage) { m.backing = "/etc/hosts" }, ErrBackingFile},
		"AES encryption":               {func(m *testImage) { m.cryptMethod = 1 }, ErrEncrypted},
		"LUKS encryption":              {func(m *testImage) { m.cryptMethod = 2 }, ErrEncrypted},
		"external data file bit":       {func(m *testImage) { m.incompatible = 1 << 2 }, ErrExternalData},
		"raw external data bit":        {func(m *testImage) { m.autoclear = 1 << 1 }, ErrExternalData},
		"external data file name":      {func(m *testImage) { m.extensionType = 0x44415441 }, ErrExternalData},
		"encryption header pointer":    {func(m *testImage) { m.extensionType = 0x0537be77 }, ErrEncrypted},
		"unknown incompatible feature": {func(m *testImage) { m.incompatible = 1 << 9 }, ErrUnsupported},
		"wrong magic":                  {func(m *testImage) { m.magic = "QFI\x00" }, ErrNotQcow2},
		"version 1":                    {func(m *testImage) { m.version = 1 }, ErrNotQcow2},
		"version 4":                    {func(m *testImage) { m.version = 4 }, ErrNotQcow2},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			m := standard()
			c.change(m)
			in := write(t, m.bytes())
			out := filepath.Join(t.TempDir(), "disk.raw")
			if _, err := Convert(context.Background(), in, out, 1<<20); !errors.Is(err, c.want) {
				t.Fatalf("err = %v, want %v", err, c.want)
			}
			assertNoOutput(t, out)
		})
	}

	t.Run("an L1 table above QEMU's limit", func(t *testing.T) {
		b := standard().bytes()
		binary.BigEndian.PutUint32(b[36:], 1<<23)
		out := filepath.Join(t.TempDir(), "disk.raw")
		if _, err := Convert(context.Background(), write(t, b), out, 1<<20); !errors.Is(err, ErrUnsupported) {
			t.Fatalf("err = %v, want ErrUnsupported", err)
		}
		assertNoOutput(t, out)
	})
	t.Run("a RAW input", func(t *testing.T) {
		in := write(t, standard().raw())
		out := filepath.Join(t.TempDir(), "disk.raw")
		if _, err := Convert(context.Background(), in, out, 1<<20); !errors.Is(err, ErrNotQcow2) {
			t.Fatalf("err = %v, want ErrNotQcow2", err)
		}
		assertNoOutput(t, out)
	})
	t.Run("an empty input", func(t *testing.T) {
		in := write(t, nil)
		out := filepath.Join(t.TempDir(), "disk.raw")
		if _, err := Convert(context.Background(), in, out, 1<<20); !errors.Is(err, ErrNotQcow2) {
			t.Fatalf("err = %v, want ErrNotQcow2", err)
		}
	})
	t.Run("a size below the image", func(t *testing.T) {
		in := write(t, standard().bytes())
		out := filepath.Join(t.TempDir(), "disk.raw")
		if _, err := Convert(context.Background(), in, out, 16*clusterSize-1); !errors.Is(err, ErrSizeTooSmall) {
			t.Fatalf("err = %v, want ErrSizeTooSmall", err)
		}
		assertNoOutput(t, out)
	})
	t.Run("an existing output", func(t *testing.T) {
		in := write(t, standard().bytes())
		out := filepath.Join(t.TempDir(), "disk.raw")
		if err := os.WriteFile(out, []byte("keep"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := Convert(context.Background(), in, out, 1<<20); !errors.Is(err, ErrOutputExists) {
			t.Fatalf("err = %v, want ErrOutputExists", err)
		}
		if b, _ := os.ReadFile(out); string(b) != "keep" {
			t.Fatal("the existing output was changed")
		}
	})
	t.Run("relative paths", func(t *testing.T) {
		if _, err := Convert(context.Background(), "in.qcow2", "/x/out.raw", 1); !errors.Is(err, ErrNotAbsolute) {
			t.Fatalf("err = %v", err)
		}
		if _, err := Convert(context.Background(), "/x/in.qcow2", "out.raw", 1); !errors.Is(err, ErrNotAbsolute) {
			t.Fatalf("err = %v", err)
		}
	})
	t.Run("a folder as input", func(t *testing.T) {
		out := filepath.Join(t.TempDir(), "disk.raw")
		if _, err := Convert(context.Background(), t.TempDir(), out, 1<<20); !errors.Is(err, ErrInputNotFile) {
			t.Fatalf("err = %v", err)
		}
	})
}

func TestCancelLeavesNoOutput(t *testing.T) {
	in := write(t, standard().bytes())
	out := filepath.Join(t.TempDir(), "disk.raw")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Convert(ctx, in, out, 1<<20); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	assertNoOutput(t, out)
}

func assertNoOutput(t *testing.T, out string) {
	t.Helper()
	for _, p := range []string{out, out + PartialSuffix} {
		if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s exists after a failure: %v", p, err)
		}
	}
}

// FuzzOpen feeds the header parser and the reader any input. Nothing may panic, and a
// backing file is never opened.
func FuzzOpen(f *testing.F) {
	f.Add(standard().bytes())
	m := standard()
	m.backing = "/etc/hosts"
	f.Add(m.bytes())
	f.Add([]byte("QFI\xfb"))
	f.Fuzz(func(t *testing.T, b []byte) {
		img, err := Open(bytes.NewReader(b))
		if err != nil {
			return
		}
		buf := make([]byte, clusterSize)
		size := img.Size()
		if size > 1<<24 {
			size = 1 << 24
		}
		for off := int64(0); off < size; off += 1 << 20 {
			_, _ = img.ReadAt(buf, off)
		}
	})
}
