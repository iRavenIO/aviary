package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"testing"
)

// Guest protocol 16 (lean context): systemFiles rise from 4
// entries and 8 KiB to 16 entries and 32 KiB, and homeFiles fall to 224 KiB. The numbers are written out
// here, not taken from the constants, so a change of a constant fails a test.

func TestProtocol13SystemFileLimits(t *testing.T) {
	if ProtocolNumber < 16 || SystemFiles != 16 || SystemFilesBytes != 32*1024 || HomeFilesBytes != 224*1024 {
		t.Fatalf("protocol %d, %d system files, %d bytes, %d home bytes; want at least 16, 16, 32768, 229376",
			ProtocolNumber, SystemFiles, SystemFilesBytes, HomeFilesBytes)
	}
}

// systemFilesOf returns n system files of 32 KiB in all, plus extra bytes on
// the last one.
func systemFilesOf(n, extra int) []SystemFile {
	out := make([]SystemFile, 0, n)
	per := 32 * 1024 / n
	for i := range n {
		size := per
		if i == n-1 {
			size = 32*1024 - per*(n-1) + extra
		}
		out = append(out, SystemFile{
			Path: fmt.Sprintf("/etc/claude-code/.claude/agents/a%02d.md", i),
			Mode: SystemFileModeShared,
			Data: bytes.Repeat([]byte{0xFF}, size),
		})
	}
	return out
}

// payloadWith marshals a valid run and then puts files in its systemFiles by
// hand, so the reader sees a list the writer would refuse.
func payloadWith(t *testing.T, files []SystemFile) []byte {
	t.Helper()
	payload, err := Marshal(contextRun([]SystemFile{{Path: "/etc/x", Mode: SystemFileModeShared, Data: []byte("x")}}, nil))
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(payload, &m); err != nil {
		t.Fatal(err)
	}
	list := make([]map[string]any, 0, len(files))
	for _, f := range files {
		list = append(list, map[string]any{"path": f.Path, "mode": f.Mode, "data": f.Data})
	}
	m["systemFiles"] = list
	out, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestSixteenSystemFilesOf32KiBAreAccepted(t *testing.T) {
	run := contextRun(systemFilesOf(16, 0), nil)
	if err := run.Validate(); err != nil {
		t.Fatalf("16 files, 32 KiB: %v", err)
	}
	payload, err := Marshal(run)
	if err != nil {
		t.Fatal(err)
	}
	if len(payload) > MaxPayload-MessageRoom {
		t.Errorf("payload %d bytes, more than %d", len(payload), MaxPayload-MessageRoom)
	}
	got, err := DecodeHostControl(payload)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	if !reflect.DeepEqual(got, run) {
		t.Error("decoded run differs")
	}
	// The hand-built payload is read too, so payloadWith makes a valid form.
	if _, err := DecodeHostControl(payloadWith(t, systemFilesOf(16, 0))); err != nil {
		t.Fatalf("hand-built 16 files: %v", err)
	}
}

// Security: a 17th entry is refused by the writer and the reader.
func TestSeventeenSystemFilesAreRefused(t *testing.T) {
	files := systemFilesOf(17, 0)
	refusedMessage(t, contextRun(files, nil), "17 system files")
	var me *MessageError
	if _, err := DecodeHostControl(payloadWith(t, files)); !errors.As(err, &me) {
		t.Errorf("decode of 17 system files: %v", err)
	}
}

// Security: one byte above 32 KiB is refused by the writer and the reader.
func TestSystemFilesOneByteAbove32KiBAreRefused(t *testing.T) {
	files := systemFilesOf(16, 1)
	refusedMessage(t, contextRun(files, nil), "32 KiB and one byte")
	var me *MessageError
	if _, err := DecodeHostControl(payloadWith(t, files)); !errors.As(err, &me) {
		t.Errorf("decode of 32 KiB and one byte: %v", err)
	}
	// One file alone above the whole limit.
	alone := []SystemFile{{Path: "/etc/x", Mode: SystemFileModeShared, Data: bytes.Repeat([]byte{1}, 32*1024+1)}}
	if _, err := DecodeHostControl(payloadWith(t, alone)); !errors.As(err, &me) {
		t.Errorf("decode of one file of 32 KiB and one byte: %v", err)
	}
}
