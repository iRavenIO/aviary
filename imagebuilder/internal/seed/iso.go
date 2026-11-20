package seed

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/kdomanski/iso9660"
)

// The seed ISO (spec 8.3 step 3): an ISO 9660 image labelled cidata that holds user-data,
// meta-data and the guest binary.
//
// The ISO 9660 package writes plain ISO 9660 with no Rock Ridge and no Joliet. It keeps a
// file name in lower case with its dashes and adds the version ";1", so the directory holds
// "user-data;1", "meta-data;1" and "aviary-guest;1". The Linux kernel's isofs driver, with its
// default "map=normal", shows a name in lower case without a trailing ";1", so cloud-init
// reads "user-data" and "meta-data" under those exact names. WriteISO reads the image back
// and refuses it unless that holds.

// ISO names cloud-init's NoCloud data source reads.
const (
	UserDataName = "user-data"
	MetaDataName = "meta-data"
)

// Errors of WriteISO.
var (
	ErrISOExists = errors.New("the seed ISO exists")
	ErrISONames  = errors.New("the seed ISO does not hold the names cloud-init reads")
	ErrNotFile   = errors.New("the guest binary is not a regular file")
)

// ISOPartialSuffix is added to the ISO's name while it is written.
const ISOPartialSuffix = ".partial"

// ISOFile is one file in the seed ISO as a reader of the image sees it.
type ISOFile struct {
	// Identifier is the file identifier as written in the directory record.
	Identifier string
	// LinuxName is the name the Linux isofs driver shows with its default options.
	LinuxName string
	// Bytes is the file's length.
	Bytes int64
	// Offset is where the file's data starts in the image.
	Offset int64
}

// ISOContents is what ReadISO finds.
type ISOContents struct {
	Label string
	Files []ISOFile
}

// WriteISO writes the seed ISO to out with the rendered seed and the guest binary at
// guestPath. out must not exist; on a failure it does not exist afterwards.
func WriteISO(out string, s Seed, guestPath string) (ISOContents, error) {
	if !filepath.IsAbs(out) || !filepath.IsAbs(guestPath) {
		return ISOContents{}, errors.New("seed: the ISO and guest paths must be absolute")
	}
	if _, err := os.Lstat(out); err == nil {
		return ISOContents{}, fmt.Errorf("%w: %s", ErrISOExists, out)
	} else if !errors.Is(err, os.ErrNotExist) {
		return ISOContents{}, err
	}
	guest, err := os.Open(guestPath)
	if err != nil {
		return ISOContents{}, err
	}
	defer func() { _ = guest.Close() }()
	st, err := guest.Stat()
	if err != nil {
		return ISOContents{}, err
	}
	if !st.Mode().IsRegular() || st.Size() == 0 {
		return ISOContents{}, fmt.Errorf("%w: %s", ErrNotFile, guestPath)
	}

	w, err := iso9660.NewWriter()
	if err != nil {
		return ISOContents{}, err
	}
	defer func() { _ = w.Cleanup() }()
	for _, f := range []struct {
		name string
		data io.Reader
	}{
		{UserDataName, bytes.NewReader(s.UserData)},
		{MetaDataName, bytes.NewReader(s.MetaData)},
		{GuestFileName, guest},
	} {
		if err := w.AddFile(f.data, f.name); err != nil {
			return ISOContents{}, fmt.Errorf("seed: add %s: %w", f.name, err)
		}
	}

	tmp := out + ISOPartialSuffix
	if err := os.Remove(tmp); err != nil && !errors.Is(err, os.ErrNotExist) {
		return ISOContents{}, err
	}
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return ISOContents{}, err
	}
	ok := false
	defer func() {
		if !ok {
			_ = f.Close()
			_ = os.Remove(tmp)
		}
	}()
	if err := w.WriteTo(f, SeedLabel); err != nil {
		return ISOContents{}, fmt.Errorf("seed: write the ISO: %w", err)
	}
	if err := f.Sync(); err != nil {
		return ISOContents{}, err
	}
	if err := f.Close(); err != nil {
		return ISOContents{}, err
	}
	contents, err := checkISO(tmp, map[string]int64{
		UserDataName:  int64(len(s.UserData)),
		MetaDataName:  int64(len(s.MetaData)),
		GuestFileName: st.Size(),
	})
	if err != nil {
		return ISOContents{}, err
	}
	if err := os.Rename(tmp, out); err != nil {
		return ISOContents{}, err
	}
	ok = true
	if d, err := os.Open(filepath.Dir(out)); err == nil {
		_ = d.Sync()
		_ = d.Close()
	}
	return contents, nil
}

// checkISO reads the image back and checks the label, the names Linux shows and the sizes.
func checkISO(path string, want map[string]int64) (ISOContents, error) {
	f, err := os.Open(path)
	if err != nil {
		return ISOContents{}, err
	}
	defer func() { _ = f.Close() }()
	c, err := ReadISO(f)
	if err != nil {
		return ISOContents{}, err
	}
	if c.Label != SeedLabel {
		return ISOContents{}, fmt.Errorf("%w: label %q", ErrISONames, c.Label)
	}
	if len(c.Files) != len(want) {
		return ISOContents{}, fmt.Errorf("%w: %d files", ErrISONames, len(c.Files))
	}
	for _, file := range c.Files {
		size, found := want[file.LinuxName]
		if !found || size != file.Bytes {
			return ISOContents{}, fmt.Errorf("%w: %q (%d bytes)", ErrISONames, file.LinuxName, file.Bytes)
		}
	}
	return c, nil
}

// Layout of ISO 9660 (ECMA-119) that ReadISO needs.
const (
	sectorSize        = 2048
	pvdSector         = 16
	pvdVolumeID       = 40
	pvdRootRecord     = 156
	recordExtent      = 2
	recordLength      = 10
	recordFlags       = 25
	recordNameLength  = 32
	recordName        = 33
	flagDirectory     = 0x02
	maxRootDirSectors = 16
)

// ReadISO reads the label of the primary volume and the files of the root folder from the
// directory records, as the Linux kernel reads them. Subfolders are listed too, so a seed with
// any extra entry fails the check. The reader is written here, not taken from the ISO 9660
// package, because that package hides the raw identifiers.
func ReadISO(ra io.ReaderAt) (ISOContents, error) {
	pvd := make([]byte, sectorSize)
	if _, err := ra.ReadAt(pvd, pvdSector*sectorSize); err != nil {
		return ISOContents{}, fmt.Errorf("seed: read the volume descriptor: %w", err)
	}
	if pvd[0] != 1 || string(pvd[1:6]) != "CD001" {
		return ISOContents{}, errors.New("seed: no ISO 9660 primary volume descriptor")
	}
	c := ISOContents{Label: strings.TrimRight(string(pvd[pvdVolumeID:pvdVolumeID+32]), " ")}
	root := pvd[pvdRootRecord : pvdRootRecord+34]
	extent := int64(binary.LittleEndian.Uint32(root[recordExtent:]))
	length := int64(binary.LittleEndian.Uint32(root[recordLength:]))
	if length <= 0 || length > maxRootDirSectors*sectorSize {
		return ISOContents{}, fmt.Errorf("seed: root folder of %d bytes", length)
	}
	dir := make([]byte, length)
	if _, err := ra.ReadAt(dir, extent*sectorSize); err != nil {
		return ISOContents{}, fmt.Errorf("seed: read the root folder: %w", err)
	}
	for off := 0; off < len(dir); {
		n := int(dir[off])
		if n == 0 {
			// The rest of the sector is padding.
			off = (off/sectorSize + 1) * sectorSize
			continue
		}
		if n < recordName+1 || off+n > len(dir) {
			return ISOContents{}, fmt.Errorf("seed: bad directory record at %d", off)
		}
		rec := dir[off : off+n]
		off += n
		nameLen := int(rec[recordNameLength])
		if recordName+nameLen > len(rec) {
			return ISOContents{}, errors.New("seed: bad file identifier")
		}
		id := string(rec[recordName : recordName+nameLen])
		if id == "\x00" || id == "\x01" {
			continue
		}
		name := LinuxISOName(id)
		if rec[recordFlags]&flagDirectory != 0 {
			name += "/"
		}
		c.Files = append(c.Files, ISOFile{
			Identifier: id,
			LinuxName:  name,
			Bytes:      int64(binary.LittleEndian.Uint32(rec[recordLength:])),
			Offset:     int64(binary.LittleEndian.Uint32(rec[recordExtent:])) * sectorSize,
		})
	}
	sort.Slice(c.Files, func(i, j int) bool { return c.Files[i].LinuxName < c.Files[j].LinuxName })
	return c, nil
}

// LinuxISOName is the name the Linux isofs driver shows for a file identifier of a volume
// with no Rock Ridge and no Joliet, under its default option "map=normal": upper case
// becomes lower case, a trailing ".;1" or ";1" is dropped, and any other ";" becomes ".".
// This follows isofs_name_translate in the kernel's fs/isofs/dir.c.
func LinuxISOName(id string) string {
	var b strings.Builder
	for i := 0; i < len(id); i++ {
		c := id[i]
		if c == 0 {
			break
		}
		if c >= 'A' && c <= 'Z' {
			c |= 0x20
		}
		if c == '.' && i == len(id)-3 && id[i+1] == ';' && id[i+2] == '1' {
			break
		}
		if c == ';' && i == len(id)-2 && id[i+1] == '1' {
			break
		}
		if c == ';' || c == '/' {
			c = '.'
		}
		b.WriteByte(c)
	}
	return b.String()
}
