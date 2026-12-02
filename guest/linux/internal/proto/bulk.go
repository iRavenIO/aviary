package proto

import (
	"encoding/binary"
	"io"
	"slices"
	"strings"
)

// Saved agent state (spec 12.1, 14.3, 14.5; plan ruling T15).
//
// The guest keeps the agent's state between runs: the files below the
// configureRun "persist" entries. They travel on the bulk channel (port 1023)
// as records, one way or the other:
//
//   - restore: the host sends restoreState on the control channel, then the
//     records on the bulk channel; the guest writes them into the home and
//     answers status stateRestored, restoreFailed (its own work on the files
//     failed) or restoreIncomplete (the stream ended early, was aborted or
//     could not be read).
//   - save: the host sends collectState on the control channel; the guest
//     sends the records on the bulk channel and answers status
//     stateCollected or collectFailed.
//
// Each transfer uses one bulk connection, which closes after it.
//
// The frames use the frame format of frame.go, with payloads of at most
// BulkPayloadBytes. A record is a file frame (mode, size, path), then data
// frames whose bytes add up to the size, exactly. An end frame closes the
// stream with the number of files, their bytes together and the number of
// things the sender skipped; a count or a total that does not match what came
// fails the transfer. An abort frame closes the stream without a result: the
// receiver drops it all. Anything out of order, beyond a limit or not below a
// persist entry fails the transfer as a whole.
//
// The Swift side is BulkFrame.swift; the fixtures in
// tests/fixtures/vsock/bulk/ bind both.

// The frame types of the bulk channel.
const (
	// BulkTypeFile starts a record: mode (2 bytes), size (8 bytes), then the
	// path, all big-endian.
	BulkTypeFile byte = 0x01
	// BulkTypeData carries 1 to BulkPayloadBytes bytes of the current file.
	BulkTypeData byte = 0x02
	// BulkTypeEnd ends the stream: files (4 bytes), bytes (8 bytes) and
	// skipped (4 bytes), big-endian.
	BulkTypeEnd byte = 0x03
	// BulkTypeAbort ends the stream without a result. Its payload is empty.
	BulkTypeAbort byte = 0x04
)

// Limits of saved agent state (plan ruling T15).
const (
	// BulkPayloadBytes limits the payload of a bulk frame.
	BulkPayloadBytes = 256 * 1024
	// BulkFiles limits the files of one transfer.
	BulkFiles = 20_000
	// BulkFileBytes limits one file.
	BulkFileBytes int64 = 64 << 20
	// BulkTotalBytes limits the files of one transfer together.
	BulkTotalBytes int64 = 256 << 20
	// BulkPathBytes limits the path of a record.
	BulkPathBytes = 1_024
	// BulkModeMax is the largest mode of a record: the permission bits, no
	// setuid, setgid or sticky bit.
	BulkModeMax = 0o777
	// BulkSkippedMax bounds skipped in the end frame: it travels in 32 bits.
	BulkSkippedMax int64 = 1<<32 - 1
	// PersistEntries limits the entries of persist in configureRun.
	PersistEntries = 8
	// PersistEntryBytes limits one persist entry, with its "~/".
	//
	// Spec is silent: the length of an entry. It is the length of the other
	// relative paths of configureRun, with room for the "~/".
	PersistEntryBytes = RelativePathBytes + 2

	bulkFileHeader = 10
	bulkEndLength  = 16
)

// PersistPrefix starts every persist entry: the guest user's home.
const PersistPrefix = "~/"

// The states the guest sends in a status message after restoreState and
// collectState. The details go to the console.
const (
	StateRestored      = "stateRestored"
	StateRestoreFailed = "restoreFailed"
	// StateRestoreIncomplete: the stream from the host ended before its end
	// frame, carried an abort frame or could not be read (plan ruling T18).
	StateRestoreIncomplete = "restoreIncomplete"
	StateCollected         = "stateCollected"
	StateCollectFailed     = "collectFailed"
)

const contextBulk = "bulk"

// RestoreState tells the guest that the records of the saved state follow on
// the bulk channel. It has no fields.
type RestoreState struct{}

// CollectState asks the guest to send the files below the persist entries on
// the bulk channel (spec 14.3). It has no fields.
type CollectState struct{}

func (RestoreState) Type() string              { return "restoreState" }
func (CollectState) Type() string              { return "collectState" }
func (RestoreState) hostControl()              {}
func (CollectState) hostControl()              {}
func (RestoreState) members() map[string]value { return nil }
func (CollectState) members() map[string]value { return nil }
func (RestoreState) Validate() error           { return nil }
func (CollectState) Validate() error           { return nil }

// ValidatePersist checks the persist entries of configureRun: at most
// PersistEntries, each "~/" and a clean relative path with no empty, "." or
// ".." component, none twice and none below another. An entry below another
// would send its files twice.
func ValidatePersist(context string, persist []string) error {
	c := check{context: context}
	if err := c.count(len(persist), "persist", PersistEntries); err != nil {
		return err
	}
	rel := make([]string, 0, len(persist))
	for _, entry := range persist {
		if err := c.str(entry, "persist", noNUL, PersistEntryBytes, false); err != nil {
			return err
		}
		r, ok := PersistRelative(entry)
		if !ok {
			return refuse(context, `"persist" has an entry that is not "~/" and a clean relative path`)
		}
		rel = append(rel, r)
	}
	for i, a := range rel {
		for j, b := range rel {
			if i != j && (a == b || strings.HasPrefix(b, a+"/")) {
				return refuse(context, `"persist" has an entry that is another one or below it`)
			}
		}
	}
	return nil
}

// PersistRelative returns a persist entry relative to the home, and false
// when it is not "~/" and a clean relative path.
func PersistRelative(entry string) (string, bool) {
	rel, ok := strings.CutPrefix(entry, PersistPrefix)
	if !ok || rel == "" || !allowed(rel, cleanRelativePath) {
		return "", false
	}
	return rel, true
}

// BelowPersist reports whether path, relative to the home, is one of the
// persist entries or below one, by whole components. rel holds the entries
// relative to the home.
func BelowPersist(path string, rel []string) bool {
	for _, r := range rel {
		if path == r || strings.HasPrefix(path, r+"/") {
			return true
		}
	}
	return false
}

// BulkFrame is one typed frame of the bulk channel.
type BulkFrame interface {
	// FrameType is the frame type byte.
	FrameType() byte
	// Validate fails when a value breaks the limits.
	Validate() error
	payload() []byte
}

// BulkFile starts a record.
type BulkFile struct {
	// Path is relative to the home, clean, at most BulkPathBytes.
	Path string
	// Mode is the permission bits, at most BulkModeMax.
	Mode int64
	// Size is the number of bytes the data frames carry, at most
	// BulkFileBytes.
	Size int64
}

// BulkData is bytes of the current file: 1 to BulkPayloadBytes.
type BulkData struct{ Bytes []byte }

// BulkEnd ends the stream.
type BulkEnd struct {
	// Files and Bytes are the number of records and their bytes together.
	Files, Bytes int64
	// Skipped is what the sender left out: links, devices, sockets, pipes and
	// names a record cannot carry.
	Skipped int64
}

// BulkAbort ends the stream without a result.
type BulkAbort struct{}

func (BulkFile) FrameType() byte  { return BulkTypeFile }
func (BulkData) FrameType() byte  { return BulkTypeData }
func (BulkEnd) FrameType() byte   { return BulkTypeEnd }
func (BulkAbort) FrameType() byte { return BulkTypeAbort }

func (m BulkFile) payload() []byte {
	out := make([]byte, bulkFileHeader, bulkFileHeader+len(m.Path))
	binary.BigEndian.PutUint16(out, uint16(m.Mode))
	binary.BigEndian.PutUint64(out[2:], uint64(m.Size))
	return append(out, m.Path...)
}

func (m BulkData) payload() []byte { return m.Bytes }

func (m BulkEnd) payload() []byte {
	out := make([]byte, bulkEndLength)
	binary.BigEndian.PutUint32(out, uint32(m.Files))
	binary.BigEndian.PutUint64(out[4:], uint64(m.Bytes))
	binary.BigEndian.PutUint32(out[12:], uint32(m.Skipped))
	return out
}

func (BulkAbort) payload() []byte { return nil }

func (m BulkFile) Validate() error {
	c := check{context: contextBulk + ", file"}
	return firstError(
		c.str(m.Path, "path", cleanRelativePath, BulkPathBytes, false),
		c.integer(m.Mode, "mode", 0, BulkModeMax),
		c.integer(m.Size, "size", 0, BulkFileBytes),
	)
}

func (m BulkData) Validate() error {
	if len(m.Bytes) == 0 || len(m.Bytes) > BulkPayloadBytes {
		return refuse(contextBulk+", data", "%d bytes, not 1 to %d", len(m.Bytes), BulkPayloadBytes)
	}
	return nil
}

func (m BulkEnd) Validate() error {
	c := check{context: contextBulk + ", end"}
	return firstError(
		c.integer(m.Files, "files", 0, BulkFiles),
		c.integer(m.Bytes, "bytes", 0, BulkTotalBytes),
		c.integer(m.Skipped, "skipped", 0, BulkSkippedMax),
	)
}

func (BulkAbort) Validate() error { return nil }

// EncodeBulkFrame returns the frame of a bulk frame. It refuses a value out of
// range.
func EncodeBulkFrame(m BulkFrame) (Frame, error) {
	if err := m.Validate(); err != nil {
		return Frame{}, err
	}
	return Frame{Type: m.FrameType(), Payload: m.payload()}, nil
}

// WriteBulkFrame writes one bulk frame to w with one call.
func WriteBulkFrame(w io.Writer, m BulkFrame) error {
	f, err := EncodeBulkFrame(m)
	if err != nil {
		return err
	}
	return WriteFrame(w, f)
}

func bulkLength(name string, got int, want string) error {
	return refuse(contextBulk, "%s frame: %d bytes, not %s", name, got, want)
}

// DecodeBulkFrame reads one bulk frame. It fails for a payload of the wrong
// length and a value out of range (a MessageError) and for an unknown type (a
// FrameError).
func DecodeBulkFrame(f Frame) (BulkFrame, error) {
	p := f.Payload
	var m BulkFrame
	switch f.Type {
	case BulkTypeFile:
		if len(p) <= bulkFileHeader || len(p) > bulkFileHeader+BulkPathBytes {
			return nil, bulkLength("file", len(p), "11 to 1034")
		}
		size := binary.BigEndian.Uint64(p[2:])
		if size > uint64(BulkFileBytes) {
			return nil, refuse(contextBulk+", file", `"size" is %d, more than %d`, size, BulkFileBytes)
		}
		m = BulkFile{
			Mode: int64(binary.BigEndian.Uint16(p)),
			Size: int64(size),
			Path: string(p[bulkFileHeader:]),
		}
	case BulkTypeData:
		m = BulkData{Bytes: append([]byte{}, p...)}
	case BulkTypeEnd:
		if len(p) != bulkEndLength {
			return nil, bulkLength("end", len(p), "16")
		}
		total := binary.BigEndian.Uint64(p[4:])
		if total > uint64(BulkTotalBytes) {
			return nil, refuse(contextBulk+", end", `"bytes" is %d, more than %d`, total, BulkTotalBytes)
		}
		m = BulkEnd{
			Files:   int64(binary.BigEndian.Uint32(p)),
			Bytes:   int64(total),
			Skipped: int64(binary.BigEndian.Uint32(p[12:])),
		}
	case BulkTypeAbort:
		if len(p) != 0 {
			return nil, bulkLength("abort", len(p), "0")
		}
		m = BulkAbort{}
	default:
		return nil, unknownFrameType(f.Type)
	}
	if err := m.Validate(); err != nil {
		return nil, err
	}
	return m, nil
}

var bulkTypes = []byte{BulkTypeFile, BulkTypeData, BulkTypeEnd, BulkTypeAbort}

// NewBulkDecoder returns a decoder for the bulk channel's byte stream: the
// four types, payloads up to BulkPayloadBytes.
func NewBulkDecoder() *Decoder {
	return NewDecoderLimit(BulkPayloadBytes, bulkTypes...)
}

// NewBulkReader returns a reader of bulk frames from a stream: the four
// types, payloads up to BulkPayloadBytes.
func NewBulkReader(r io.Reader) *Reader {
	return &Reader{r: r, allowed: newTypeSet(bulkTypes), limit: BulkPayloadBytes}
}

// BulkResult is what one finished transfer held.
type BulkResult struct {
	Files, Bytes, Skipped int64
}

// BulkReceiver checks the order and the limits of one transfer, frame by
// frame. It holds no file bytes: the caller writes them. After an error, an
// end or an abort it refuses every later frame.
type BulkReceiver struct {
	persist []string // relative to the home
	files   int64
	total   int64
	current *BulkFile
	got     int64
	paths   map[string]bool // the files received
	done    bool
	aborted bool
	err     error
	result  BulkResult
}

// NewBulkReceiver returns a receiver for records below the persist entries
// (each "~/..."). With no valid entry every record is refused.
func NewBulkReceiver(persist []string) *BulkReceiver {
	return &BulkReceiver{persist: PersistPaths(persist), paths: map[string]bool{}}
}

// Take checks one frame. It fails on a frame out of order, a record that is
// not below a persist entry, a path that was sent before or that is a file
// and a folder at once, a limit passed, and an end frame whose numbers do not
// match what came.
func (r *BulkReceiver) Take(m BulkFrame) error {
	if r.err != nil {
		return r.err
	}
	if err := r.take(m); err != nil {
		r.err = err
		return err
	}
	return nil
}

func (r *BulkReceiver) take(m BulkFrame) error {
	if r.done || r.aborted {
		return refuse(contextBulk, "a frame after the end of the stream")
	}
	if err := m.Validate(); err != nil {
		return err
	}
	switch m := m.(type) {
	case BulkFile:
		if r.current != nil {
			return refuse(contextBulk, "a file frame before the data of %q was complete", r.current.Path)
		}
		if r.files+1 > BulkFiles {
			return refuse(contextBulk, "more than %d files", BulkFiles)
		}
		if r.total+m.Size > BulkTotalBytes {
			return refuse(contextBulk, "more than %d bytes together", BulkTotalBytes)
		}
		if !BelowPersist(m.Path, r.persist) {
			return refuse(contextBulk, "a record that is not below a persist entry")
		}
		if r.paths[m.Path] {
			return refuse(contextBulk, "a path that was sent before")
		}
		// A record below a file that came before. The other way round (a
		// file where a folder of an earlier record is) is not looked for: it
		// would need every folder held, and the writer refuses it anyway.
		for i := range len(m.Path) {
			if m.Path[i] == '/' && r.paths[m.Path[:i]] {
				return refuse(contextBulk, "a record below a file that was sent before")
			}
		}
		r.paths[m.Path] = true
		r.files++
		r.total += m.Size
		file := m
		r.current, r.got = &file, 0
		r.closeEmpty()
	case BulkData:
		if r.current == nil {
			return refuse(contextBulk, "a data frame outside a record")
		}
		if r.got+int64(len(m.Bytes)) > r.current.Size {
			return refuse(contextBulk, "more data than the size of %q", r.current.Path)
		}
		r.got += int64(len(m.Bytes))
		r.closeEmpty()
	case BulkEnd:
		if r.current != nil {
			return refuse(contextBulk, "the end frame before the data of %q was complete", r.current.Path)
		}
		if m.Files != r.files || m.Bytes != r.total {
			return refuse(contextBulk, "the end frame names %d files and %d bytes; %d and %d came",
				m.Files, m.Bytes, r.files, r.total)
		}
		r.done = true
		r.result = BulkResult{Files: r.files, Bytes: r.total, Skipped: m.Skipped}
	case BulkAbort:
		r.aborted = true
	}
	return nil
}

// closeEmpty ends the current record once all its bytes came.
func (r *BulkReceiver) closeEmpty() {
	if r.current != nil && r.got == r.current.Size {
		r.current = nil
	}
}

// Current is the record whose data is being received, or nil.
func (r *BulkReceiver) Current() *BulkFile { return r.current }

// Done reports whether a valid end frame came; Result is then the transfer's.
func (r *BulkReceiver) Done() bool { return r.done }

// Aborted reports whether the sender gave up.
func (r *BulkReceiver) Aborted() bool { return r.aborted }

// Result is the transfer's numbers once Done.
func (r *BulkReceiver) Result() BulkResult { return r.result }

// Finish is called when the stream ends. It fails unless an end frame came.
func (r *BulkReceiver) Finish() error {
	switch {
	case r.err != nil:
		return r.err
	case r.aborted:
		return refuse(contextBulk, "the sender gave up the transfer")
	case !r.done:
		return refuse(contextBulk, "the stream ended before its end frame")
	}
	return nil
}

// PersistPaths returns the persist entries relative to the home, sorted. An
// entry that is not valid is left out.
func PersistPaths(persist []string) []string {
	out := []string{}
	for _, e := range persist {
		if r, ok := PersistRelative(e); ok {
			out = append(out, r)
		}
	}
	slices.Sort(out)
	return out
}
