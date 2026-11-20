// Package qcow converts the qcow2 cloud image to the RAW disk that Virtualization.framework
// reads (spec 8.3 step 2), with Lima's go-qcow2reader.
//
// Clusters that are unallocated or read as zeros stay holes, so the RAW file is sparse. The
// file is then grown to the requested size, which stays sparse too. The output is written to
// a temporary file beside it and renamed into place only when the conversion succeeded.
package qcow

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/lima-vm/go-qcow2reader/convert"
	"github.com/lima-vm/go-qcow2reader/image"
	"github.com/lima-vm/go-qcow2reader/image/qcow2"
)

// Errors returned by this package.
var (
	ErrNotQcow2      = errors.New("the input is not a qcow2 image")
	ErrBackingFile   = errors.New("the image has a backing file")
	ErrEncrypted     = errors.New("the image is encrypted")
	ErrExternalData  = errors.New("the image keeps its data in an external file")
	ErrUnsupported   = errors.New("the image uses a qcow2 feature the converter cannot read")
	ErrSizeTooSmall  = errors.New("the requested size is smaller than the image")
	ErrOutputExists  = errors.New("the output file exists")
	ErrNotAbsolute   = errors.New("the path is not absolute")
	ErrInputNotFile  = errors.New("the input is not a regular file")
	errBackingOpened = errors.New("a backing image may not be opened")
)

// PartialSuffix is added to the output's name while it is written.
const PartialSuffix = ".partial"

// QEMU's limits (QCOW_MAX_L1_SIZE and QCOW_MAX_SNAPSHOTS in block/qcow2.h).
const (
	maxL1Bytes   = 32 << 20
	maxSnapshots = 65536
)

// Feature bits of the qcow2 header, version 3 (qemu docs/interop/qcow2.txt).
const (
	incompatibleExternalData = 1 << 2
	autoclearRawExternalData = 1 << 1
)

// Result describes a finished conversion.
type Result struct {
	// Path is the RAW file.
	Path string `json:"path"`
	// Bytes is the RAW file's size after growing.
	Bytes int64 `json:"bytes"`
	// VirtualBytes is the qcow2 image's virtual size.
	VirtualBytes int64 `json:"virtualBytes"`
}

// readerOnly hides the file's name from the qcow2 reader, so it can never resolve and open a
// backing file next to the input.
type readerOnly struct{ ra io.ReaderAt }

func (r readerOnly) ReadAt(p []byte, off int64) (int, error) { return r.ra.ReadAt(p, off) }

// CheckHeader refuses anything that is not a plain qcow2 image: another format, a backing
// file, encryption or an external data file. It reads only the header.
func CheckHeader(ra io.ReaderAt) error {
	r := io.NewSectionReader(ra, 0, 1<<20)
	var v2 qcow2.HeaderFieldsV2
	if err := binary.Read(r, binary.BigEndian, &v2); err != nil {
		return fmt.Errorf("%w: %v", ErrNotQcow2, err)
	}
	if string(v2.Magic[:]) != qcow2.Magic {
		return ErrNotQcow2
	}
	if v2.Version != 2 && v2.Version != 3 {
		return fmt.Errorf("%w: version %d", ErrNotQcow2, v2.Version)
	}
	if v2.BackingFileOffset != 0 || v2.BackingFileSize != 0 {
		return ErrBackingFile
	}
	if v2.CryptMethod != qcow2.CryptMethodNone {
		return fmt.Errorf("%w: method %d", ErrEncrypted, v2.CryptMethod)
	}
	headerLength := uint64(72)
	if v2.Version == 3 {
		var v3 qcow2.HeaderFieldsV3
		if err := binary.Read(r, binary.BigEndian, &v3); err != nil {
			return fmt.Errorf("%w: %v", ErrNotQcow2, err)
		}
		if uint64(v3.IncompatibleFeatures)&incompatibleExternalData != 0 ||
			uint64(v3.AutoclearFeatures)&autoclearRawExternalData != 0 {
			return ErrExternalData
		}
		headerLength = uint64(v3.HeaderLength)
	}
	if v2.ClusterBits < 9 || v2.ClusterBits > 21 {
		return fmt.Errorf("%w: cluster bits %d", ErrUnsupported, v2.ClusterBits)
	}
	// The reader allocates the L1 table and the snapshot list from these counts, so they are
	// held to QEMU's own limits before it runs.
	if uint64(v2.L1Size)*8 > maxL1Bytes || v2.NbSnapshots > maxSnapshots {
		return fmt.Errorf("%w: L1 table of %d entries, %d snapshots", ErrUnsupported, v2.L1Size, v2.NbSnapshots)
	}
	// The reader turns these offsets into signed file positions. A value above the largest
	// signed 64-bit number becomes negative there and makes the reader panic (found by
	// FuzzOpen), so such a header is refused here.
	const maxOffset = uint64(1)<<63 - 1
	if v2.L1TableOffset > maxOffset || v2.RefcountTableOffset > maxOffset || v2.SnapshotsOffset > maxOffset {
		return fmt.Errorf("%w: a table offset beyond the largest file position", ErrUnsupported)
	}
	// The image Aviary converts is a stock cloud image, which holds no snapshots. An image
	// with snapshots is refused, so the reader never parses a snapshot table.
	if v2.NbSnapshots != 0 {
		return fmt.Errorf("%w: the image holds %d snapshots", ErrUnsupported, v2.NbSnapshots)
	}
	return checkExtensions(ra, headerLength, uint64(1)<<v2.ClusterBits)
}

// Header extension types that name a file or key outside the image.
const (
	extensionEnd                = 0
	extensionExternalDataFile   = 0x44415441
	extensionEncryptionPointers = 0x0537be77
)

// checkExtensions walks the header extensions, which lie in the first cluster after the
// header. The reader only warns about extensions it cannot read, so the walk is done here
// and a malformed list is refused.
func checkExtensions(ra io.ReaderAt, start, clusterSize uint64) error {
	if start < 72 || start >= clusterSize {
		return fmt.Errorf("%w: header length %d", ErrUnsupported, start)
	}
	var head [8]byte
	off := start
	for range 256 {
		if off+8 > clusterSize {
			break
		}
		if _, err := ra.ReadAt(head[:], int64(off)); err != nil {
			return fmt.Errorf("%w: header extensions: %v", ErrUnsupported, err)
		}
		typ := binary.BigEndian.Uint32(head[0:4])
		length := uint64(binary.BigEndian.Uint32(head[4:8]))
		switch typ {
		case extensionEnd:
			return nil
		case extensionExternalDataFile:
			return ErrExternalData
		case extensionEncryptionPointers:
			return ErrEncrypted
		}
		off += 8 + (length+7)&^7
	}
	return fmt.Errorf("%w: the header extensions have no end", ErrUnsupported)
}

// openGuarded calls the reader and turns a panic inside it into an error. The header checks
// above refuse the inputs known to make it panic; this guard is for the ones not yet known,
// so a malformed download can fail a conversion but never crash the helper.
func openGuarded(ra io.ReaderAt, backing func(io.ReaderAt, image.Type) (image.Image, error)) (img *qcow2.Qcow2, err error) {
	defer func() {
		if r := recover(); r != nil {
			img, err = nil, fmt.Errorf("%w: the reader failed on this image: %v", ErrUnsupported, r)
		}
	}()
	return qcow2.Open(ra, backing)
}

// Open checks the header and opens the image for reading. The caller keeps ra open while
// it uses the image.
func Open(ra io.ReaderAt) (*qcow2.Qcow2, error) {
	if err := CheckHeader(ra); err != nil {
		return nil, err
	}
	refuse := func(io.ReaderAt, image.Type) (image.Image, error) { return nil, errBackingOpened }
	img, err := openGuarded(readerOnly{ra}, refuse)
	if err != nil {
		if errors.Is(err, qcow2.ErrNotQcow2) {
			return nil, fmt.Errorf("%w: %v", ErrNotQcow2, err)
		}
		return nil, fmt.Errorf("%w: %v", ErrUnsupported, err)
	}
	for _, ext := range img.HeaderExtensions {
		switch ext.Type {
		case qcow2.HeaderExtensionTypeExternalDataFileNameString:
			return nil, ErrExternalData
		case qcow2.HeaderExtensionTypeFullDiskEncryptionHeaderPointer:
			return nil, ErrEncrypted
		}
	}
	if err := img.Readable(); err != nil {
		switch {
		case errors.Is(err, qcow2.ErrUnsupportedBackingFile):
			return nil, fmt.Errorf("%w: %v", ErrBackingFile, err)
		case errors.Is(err, qcow2.ErrUnsupportedEncryption):
			return nil, fmt.Errorf("%w: %v", ErrEncrypted, err)
		}
		return nil, fmt.Errorf("%w: %v", ErrUnsupported, err)
	}
	if img.Size() <= 0 {
		return nil, fmt.Errorf("%w: virtual size %d", ErrUnsupported, img.Size())
	}
	return img, nil
}

// ctxWriterAt stops the conversion when the context ends.
type ctxWriterAt struct {
	ctx context.Context
	w   io.WriterAt
}

func (c ctxWriterAt) WriteAt(p []byte, off int64) (int, error) {
	if err := c.ctx.Err(); err != nil {
		return 0, err
	}
	return c.w.WriteAt(p, off)
}

// Convert writes the qcow2 image in to the RAW file out and grows out to size bytes. out must
// not exist. On any failure out does not exist afterwards.
//
// Spec is silent: a size equal to the image's virtual size is accepted; a smaller one is
// refused, because it would cut the disk.
func Convert(ctx context.Context, in, out string, size int64) (Result, error) {
	if !filepath.IsAbs(in) || !filepath.IsAbs(out) {
		return Result{}, ErrNotAbsolute
	}
	if _, err := os.Lstat(out); err == nil {
		return Result{}, fmt.Errorf("%w: %s", ErrOutputExists, out)
	} else if !errors.Is(err, os.ErrNotExist) {
		return Result{}, err
	}
	f, err := os.Open(in)
	if err != nil {
		return Result{}, err
	}
	defer func() { _ = f.Close() }()
	st, err := f.Stat()
	if err != nil {
		return Result{}, err
	}
	if !st.Mode().IsRegular() {
		return Result{}, ErrInputNotFile
	}
	img, err := Open(f)
	if err != nil {
		return Result{}, err
	}
	if size < img.Size() {
		return Result{}, fmt.Errorf("%w: %d bytes requested, the image is %d bytes", ErrSizeTooSmall, size, img.Size())
	}

	tmp := out + PartialSuffix
	if err := os.Remove(tmp); err != nil && !errors.Is(err, os.ErrNotExist) {
		return Result{}, err
	}
	w, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return Result{}, err
	}
	ok := false
	defer func() {
		if !ok {
			_ = w.Close()
			_ = os.Remove(tmp)
		}
	}()
	// The target must be new and empty for the holes to stay holes. Growing it first keeps
	// every hole sparse.
	if err := w.Truncate(size); err != nil {
		return Result{}, err
	}
	if err := convert.Convert(ctxWriterAt{ctx: ctx, w: w}, img, convert.Options{}); err != nil {
		return Result{}, fmt.Errorf("convert: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return Result{}, err
	}
	if err := w.Sync(); err != nil {
		return Result{}, err
	}
	if err := w.Close(); err != nil {
		return Result{}, err
	}
	if err := os.Rename(tmp, out); err != nil {
		return Result{}, err
	}
	ok = true
	if d, err := os.Open(filepath.Dir(out)); err == nil {
		_ = d.Sync()
		_ = d.Close()
	}
	return Result{Path: out, Bytes: size, VirtualBytes: img.Size()}, nil
}
