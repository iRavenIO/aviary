// Package wire holds the messages av-diff reads and writes (plan ruling H6).
//
// The daemon writes one start message (tree mode) or one file request (file mode) to the
// helper's standard input. The helper writes JSON Lines to standard output: `change` records
// and one `summary` in tree mode, `hunk` records and one `end` in file mode, and a `limit`
// record instead of the rest when a limit of H6 is passed.
package wire

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path"
	"strings"
	"sync"
	"unicode/utf8"
)

// Version is the only message version this helper reads.
const Version = 1

// The limits of plan ruling H6. A start message may lower them, never raise them.
const (
	MaxFiles         = 200_000
	MaxPathBytes     = 4 * 1024
	MaxRecordBytes   = 64 * 1024
	MaxFileDiffBytes = 2 * 1024 * 1024
	TreeSeconds      = 120
	FileSeconds      = 10
	// MaxNameBytes is the longest name of one path part (spec 9.14).
	MaxNameBytes = 255
)

// Limits on the start message itself. Spec is silent: these bound what the daemon may send.
const (
	MaxStartBytes   = 1024 * 1024
	MaxPatterns     = 4096
	MaxPatternBytes = 4096
	MaxReasonBytes  = 1024
	MaxNames        = 1024
	MaxRequestBytes = 16 * 1024
)

// Record types.
const (
	TypeChange  = "change"
	TypeSummary = "summary"
	TypeLimit   = "limit"
	TypeHunk    = "hunk"
	TypeEnd     = "end"
)

// Kinds of change (plan ruling H11).
const (
	KindAdded       = "added"
	KindModified    = "modified"
	KindModeChanged = "modeChanged"
	KindDeleted     = "deleted"
	KindRenamed     = "renamed"
	KindTypeChanged = "typeChanged"
)

// Flags the helper can know (plan ruling H15). `protected` is matched by the daemon.
const (
	FlagExecutableAdded = "executableAdded"
	FlagSymlink         = "symlink"
	FlagSpecial         = "special"
	FlagHiddenChars     = "hiddenChars"
	FlagLarge           = "large"
	FlagBinary          = "binary"
	FlagIgnored         = "ignored"
	FlagNotAppliable    = "notAppliable"
)

// Entry types in a change record.
const (
	EntryFile    = "file"
	EntrySymlink = "symlink"
	EntrySpecial = "special"
)

// Names of the limits in a `limit` record.
const (
	LimitFiles     = "files"
	LimitPathBytes = "pathBytes"
	LimitRecord    = "recordBytes"
	LimitTime      = "time"
)

// Pattern is one excluded pattern sent by the daemon (plan ruling H13).
//
// Matching follows the daemon's `Exclusions.matches`: case is ignored; a leading `./` or
// `**/` and a trailing `/` are dropped; a pattern without a slash matches one name at any
// depth; a pattern with a slash is anchored at the root and `*` does not cross a slash.
// Spec is silent on the wire form: `Keep` marks an exception (such as `.env.example`) that
// wins over every other pattern for the same name, and `FilesOnly` limits a pattern to the
// last part of a path, as the built-in names are.
type Pattern struct {
	Pattern   string `json:"pattern"`
	Reason    string `json:"reason,omitempty"`
	Keep      bool   `json:"keep,omitempty"`
	FilesOnly bool   `json:"filesOnly,omitempty"`
}

// Limits a start message may lower. Zero keeps the H6 value.
type Limits struct {
	MaxFiles       int `json:"maxFiles,omitempty"`
	MaxPathBytes   int `json:"maxPathBytes,omitempty"`
	MaxRecordBytes int `json:"maxRecordBytes,omitempty"`
	TreeSeconds    int `json:"treeSeconds,omitempty"`
}

// Start is the message the daemon writes to the tree mode's standard input.
type Start struct {
	V       int       `json:"v"`
	Exclude []Pattern `json:"exclude"`
	// VMLocal are folder names that stay in the VM (spec 9.4), skipped at any depth.
	VMLocal []string `json:"vmLocal"`
	// AviaryFiles are paths relative to the root that are Aviary's own; each is skipped with
	// everything below it. Spec is silent on their form: exact, case-sensitive paths.
	AviaryFiles []string `json:"aviaryFiles"`
	Limits      Limits   `json:"limits"`
}

// FileRequest is the message the daemon writes to the file mode's standard input.
// Spec is silent on its form: a JSON object, so that a name holding a newline is carried.
type FileRequest struct {
	V    int    `json:"v"`
	Path string `json:"path"`
}

// Effective returns the limits with every zero replaced by its H6 value.
func (l Limits) Effective() Limits {
	if l.MaxFiles == 0 {
		l.MaxFiles = MaxFiles
	}
	if l.MaxPathBytes == 0 {
		l.MaxPathBytes = MaxPathBytes
	}
	if l.MaxRecordBytes == 0 {
		l.MaxRecordBytes = MaxRecordBytes
	}
	if l.TreeSeconds == 0 {
		l.TreeSeconds = TreeSeconds
	}
	return l
}

// ErrBadMessage is wrapped by every decoding error.
var ErrBadMessage = errors.New("bad message")

func bad(format string, args ...any) error {
	return fmt.Errorf("%w: "+format, append([]any{ErrBadMessage}, args...)...)
}

// decodeStrict reads exactly one JSON object of at most max bytes, with no unknown field
// and nothing after it.
func decodeStrict(r io.Reader, max int, into any) error {
	data, err := io.ReadAll(io.LimitReader(r, int64(max)+1))
	if err != nil {
		return bad("read: %v", err)
	}
	if len(data) > max {
		return bad("message over %d bytes", max)
	}
	if !utf8.Valid(data) {
		return bad("message is not valid UTF-8")
	}
	trimmed := bytes.TrimLeft(data, " \t\r\n")
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return bad("message is not a JSON object")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(into); err != nil {
		return bad("decode: %v", err)
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return bad("data after the message")
	}
	return nil
}

// DecodeStart reads and checks a start message.
func DecodeStart(r io.Reader) (Start, error) {
	var s Start
	if err := decodeStrict(r, MaxStartBytes, &s); err != nil {
		return Start{}, err
	}
	if err := s.check(); err != nil {
		return Start{}, err
	}
	return s, nil
}

func (s Start) check() error {
	if s.V != Version {
		return bad("version %d, want %d", s.V, Version)
	}
	if len(s.Exclude) > MaxPatterns {
		return bad("more than %d patterns", MaxPatterns)
	}
	for _, p := range s.Exclude {
		if err := checkPattern(p); err != nil {
			return err
		}
	}
	if len(s.VMLocal) > MaxNames || len(s.AviaryFiles) > MaxNames {
		return bad("more than %d names", MaxNames)
	}
	for _, n := range s.VMLocal {
		if strings.Contains(n, "/") || CheckRelPath(n, MaxNameBytes) != nil {
			return bad("vmLocal name %q is not one name", n)
		}
	}
	for _, p := range s.AviaryFiles {
		if err := CheckRelPath(p, MaxPathBytes); err != nil {
			return bad("aviaryFiles: %v", err)
		}
	}
	return s.Limits.check()
}

func (l Limits) check() error {
	pairs := []struct {
		name     string
		got, max int
	}{
		{"maxFiles", l.MaxFiles, MaxFiles},
		{"maxPathBytes", l.MaxPathBytes, MaxPathBytes},
		{"maxRecordBytes", l.MaxRecordBytes, MaxRecordBytes},
		{"treeSeconds", l.TreeSeconds, TreeSeconds},
	}
	for _, p := range pairs {
		if p.got < 0 || p.got > p.max {
			return bad("limit %s is %d, allowed 0 to %d", p.name, p.got, p.max)
		}
	}
	if l.MaxRecordBytes != 0 && l.MaxRecordBytes < 2*MaxPathBytes+1024 {
		return bad("limit maxRecordBytes is below what one change record needs")
	}
	return nil
}

func checkPattern(p Pattern) error {
	if len(p.Pattern) == 0 || len(p.Pattern) > MaxPatternBytes {
		return bad("pattern length %d", len(p.Pattern))
	}
	if len(p.Reason) > MaxReasonBytes {
		return bad("reason over %d bytes", MaxReasonBytes)
	}
	if strings.ContainsRune(p.Pattern, 0) || strings.ContainsRune(p.Reason, 0) {
		return bad("NUL in a pattern")
	}
	if _, err := path.Match(p.Pattern, ""); err != nil {
		return bad("pattern %q: %v", p.Pattern, err)
	}
	return nil
}

// DecodeFileRequest reads and checks a file mode request.
func DecodeFileRequest(r io.Reader) (FileRequest, error) {
	var q FileRequest
	if err := decodeStrict(r, MaxRequestBytes, &q); err != nil {
		return FileRequest{}, err
	}
	if q.V != Version {
		return FileRequest{}, bad("version %d, want %d", q.V, Version)
	}
	if err := CheckRelPath(q.Path, MaxPathBytes); err != nil {
		return FileRequest{}, bad("path: %v", err)
	}
	return q, nil
}

// CheckRelPath refuses an empty, absolute or over-long path, a NUL, an empty part, a `.` or
// `..` part, and a part over 255 bytes (plan ruling H7).
func CheckRelPath(p string, maxBytes int) error {
	if p == "" {
		return errors.New("empty path")
	}
	if len(p) > maxBytes {
		return fmt.Errorf("path over %d bytes", maxBytes)
	}
	if strings.ContainsRune(p, 0) {
		return errors.New("NUL in path")
	}
	if p[0] == '/' {
		return errors.New("absolute path")
	}
	for part := range strings.SplitSeq(p, "/") {
		switch {
		case part == "":
			return errors.New("empty part in path")
		case part == "." || part == "..":
			return errors.New("dot part in path")
		case len(part) > MaxNameBytes:
			return fmt.Errorf("name over %d bytes", MaxNameBytes)
		}
	}
	return nil
}

// Change is one `change` record. A path that is not valid UTF-8 travels in PathBase64 (and
// FromBase64), since JSON would replace its bytes; Path (and From) are then empty.
type Change struct {
	Type       string   `json:"type"`
	Kind       string   `json:"kind"`
	Path       string   `json:"path,omitempty"`
	PathBase64 string   `json:"pathBase64,omitempty"`
	From       string   `json:"from,omitempty"`
	FromBase64 string   `json:"fromBase64,omitempty"`
	BaseType   string   `json:"baseType,omitempty"`
	HeadType   string   `json:"headType,omitempty"`
	BaseHash   string   `json:"baseHash,omitempty"`
	HeadHash   string   `json:"headHash,omitempty"`
	BaseMode   *uint32  `json:"baseMode,omitempty"`
	HeadMode   *uint32  `json:"headMode,omitempty"`
	BaseSize   *int64   `json:"baseSize,omitempty"`
	HeadSize   *int64   `json:"headSize,omitempty"`
	Flags      []string `json:"flags,omitempty"`
	Reason     string   `json:"reason,omitempty"`
}

// Summary is the last record of a tree run.
type Summary struct {
	Type         string `json:"type"`
	Changes      int    `json:"changes"`
	Added        int    `json:"added"`
	Modified     int    `json:"modified"`
	ModeChanged  int    `json:"modeChanged"`
	Deleted      int    `json:"deleted"`
	Renamed      int    `json:"renamed"`
	TypeChanged  int    `json:"typeChanged"`
	Ignored      int    `json:"ignored"`
	Excluded     int    `json:"excluded"`
	NotAppliable int    `json:"notAppliable"`
	BaseEntries  int    `json:"baseEntries"`
	HeadEntries  int    `json:"headEntries"`
}

// Limit is written instead of the rest of the output when a limit is passed.
type Limit struct {
	Type  string `json:"type"`
	Limit string `json:"limit"`
	Max   int    `json:"max"`
}

// Line is one line of a hunk: Op is " " (both sides), "-" (base only) or "+" (head only).
type Line struct {
	Op   string `json:"op"`
	Text string `json:"text"`
}

// Hunk is one `hunk` record. Starts count from 1.
type Hunk struct {
	Type      string `json:"type"`
	BaseStart int    `json:"baseStart"`
	BaseLines int    `json:"baseLines"`
	HeadStart int    `json:"headStart"`
	HeadLines int    `json:"headLines"`
	Lines     []Line `json:"lines"`
}

// End closes a file run. Reason is set when no text diff was made for a reason other than
// binary content: "symlink", "special", "folder" or "absent".
type End struct {
	Type      string `json:"type"`
	Binary    bool   `json:"binary"`
	Truncated bool   `json:"truncated"`
	Reason    string `json:"reason,omitempty"`
	BaseHash  string `json:"baseHash,omitempty"`
	HeadHash  string `json:"headHash,omitempty"`
	BaseSize  *int64 `json:"baseSize,omitempty"`
	HeadSize  *int64 `json:"headSize,omitempty"`
}

// LimitError reports which limit was passed.
type LimitError struct {
	Limit string
	Max   int
}

func (e *LimitError) Error() string { return fmt.Sprintf("limit %s (%d) passed", e.Limit, e.Max) }

// Writer writes records, one JSON object per line, refuses a record over the record limit,
// and is safe for use by a timer goroutine. After Close nothing more is written.
type Writer struct {
	mu        sync.Mutex
	w         *bufio.Writer
	maxRecord int
	closed    bool
}

// NewWriter returns a Writer with the given record limit.
func NewWriter(w io.Writer, maxRecord int) *Writer {
	return &Writer{w: bufio.NewWriterSize(w, 64*1024), maxRecord: maxRecord}
}

// Write encodes one record. A record over the limit gives a *LimitError and is not written.
func (w *Writer) Write(rec any) error {
	data, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	if len(data)+1 > w.maxRecord {
		return &LimitError{Limit: LimitRecord, Max: w.maxRecord}
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return errors.New("writer closed")
	}
	return w.writeLine(data)
}

// writeLine flushes only between records, so the output never ends inside a record.
func (w *Writer) writeLine(data []byte) error {
	if w.w.Available() < len(data)+1 {
		if err := w.w.Flush(); err != nil {
			return err
		}
	}
	if _, err := w.w.Write(data); err != nil {
		return err
	}
	return w.w.WriteByte('\n')
}

// Close flushes and stops further writes. It reports false when the writer was already
// closed, so a timer and the main path never both finish the output.
func (w *Writer) Close() (bool, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return false, nil
	}
	w.closed = true
	return true, w.w.Flush()
}

// Abort writes the limit record after the whole records written so far, flushes and
// closes. It reports false when the writer was already closed.
func (w *Writer) Abort(l Limit) (bool, error) {
	l.Type = TypeLimit
	data, err := json.Marshal(l)
	if err != nil {
		return false, err
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return false, nil
	}
	w.closed = true
	if err := w.writeLine(data); err != nil {
		return true, err
	}
	return true, w.w.Flush()
}
