package proto

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// Guest protocol 6 (context plan, stage 3, rulings S1, S6, S7): systemFiles and
// contextFiles in configureRun and the context messages. The fixtures carry one
// case for each refusal that fits; the tests here add the byte limits a
// fixture would make too large, and the checks of what the code writes.

const fixtureSettingsPath = "/etc/claude-code/managed-settings.d/50-aviary-run.json"

func contextRun(system []SystemFile, context []ContextFile) ConfigureRun {
	return runWith(func(r *ConfigureRun) {
		r.SystemFiles = system
		r.ContextFiles = context
	})
}

func claudeMD() ContextFile {
	return ContextFile{ID: "claude-md", Base: ContextBaseWorkspace, Path: "CLAUDE.md"}
}

// contextExpectedValues are the value cases of gen_context_fixtures.py: the
// Swift test's GuestFixtures.contextExpected.
func contextExpectedValues() map[string]Message {
	settings := SystemFile{Path: fixtureSettingsPath, Mode: "0644", Data: []byte("{}\n")}
	memory := ContextFile{ID: "memory", Base: ContextBaseHome, Path: ".claude/projects", Folder: true}
	var maxSystem []SystemFile
	for i := range 3 {
		maxSystem = append(maxSystem, SystemFile{Path: fmt.Sprintf("/etc/a%d", i), Mode: "0600", Data: []byte("x")})
	}
	maxSystem = append(maxSystem, SystemFile{
		Path: "/etc/" + strings.Repeat("b", 251), Mode: "0644", Data: []byte("{}\n"),
	})
	var maxContext []ContextFile
	for i := range 15 {
		maxContext = append(maxContext, ContextFile{
			ID: fmt.Sprintf("e%02d", i), Base: ContextBaseWorkspace, Path: fmt.Sprintf("f%d", i),
		})
	}
	maxContext = append(maxContext, ContextFile{
		ID: strings.Repeat("z", 32), Base: ContextBaseHome, Path: strings.Repeat("p", 512), Folder: true,
	})
	var maxFiles []ContextListedFile
	for i := range 63 {
		maxFiles = append(maxFiles, ContextListedFile{Name: fmt.Sprintf("f%02d", i), Size: MaxSafeInteger})
	}
	maxFiles = append(maxFiles, ContextListedFile{Name: strings.Repeat("n", 512), Size: 1})
	none := []ContextListedFile{}
	return map[string]Message{
		"configure-run-context":           contextRun([]SystemFile{settings}, []ContextFile{claudeMD(), memory}),
		"configure-run-system-files-max":  contextRun(maxSystem, nil),
		"configure-run-context-files-max": contextRun(nil, maxContext),
		"context-list":                    ContextList{Request: 1, Entry: "claude-md"},
		"context-list-max":                ContextList{Request: MaxSafeInteger, Entry: strings.Repeat("a", 32)},
		"context-list-request-zero":       ContextList{Request: 0, Entry: "claude-md"},
		"context-read":                    ContextRead{Request: 2, Entry: "memory", Index: 0},
		"context-read-index-max":          ContextRead{Request: 2, Entry: "memory", Index: 63},
		"context-listed": ContextListed{Request: 1, Status: ContextStatusOK, Files: []ContextListedFile{
			{Name: "a.md", Size: 10}, {Name: "sub/b.md", Size: 0},
		}},
		"context-listed-file-entry": ContextListed{Request: 1, Status: ContextStatusOK,
			Files: []ContextListedFile{{Name: "", Size: 5}}},
		"context-listed-not-found": ContextListed{Request: 1, Status: ContextStatusNotFound, Files: none},
		"context-listed-refused":   ContextListed{Request: 1, Status: ContextStatusRefused, Files: none},
		"context-listed-failed":    ContextListed{Request: 1, Status: ContextStatusFailed, Files: none},
		"context-listed-max":       ContextListed{Request: MaxSafeInteger, Status: ContextStatusOK, Files: maxFiles},
		"context-data":             ContextData{Request: 2, Status: ContextStatusOK, Size: 5, Data: []byte("hello")},
		"context-data-truncated": ContextData{
			Request: 2, Status: ContextStatusOK, Size: 1000, Data: []byte("hello"), Truncated: true,
		},
		"context-data-empty-file": ContextData{Request: 2, Status: ContextStatusOK, Size: 0, Data: []byte{}},
		"context-data-binary": ContextData{
			Request: 2, Status: ContextStatusOK, Size: 4, Data: []byte{0x00, 0xFF, 0x1B, 0x0A},
		},
		"context-data-notFound": ContextData{Request: 2, Status: ContextStatusNotFound, Data: []byte{}},
		"context-data-refused":  ContextData{Request: 2, Status: ContextStatusRefused, Data: []byte{}},
		"context-data-failed":   ContextData{Request: 2, Status: ContextStatusFailed, Data: []byte{}},
	}
}

// Without the two lists the message has neither field, so a guest of protocol
// 5 still reads it.
func TestNoSystemOrContextFilesSendsNoField(t *testing.T) {
	payload, err := Marshal(baseConfigureRun())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(payload), "systemFiles") || strings.Contains(string(payload), "contextFiles") {
		t.Errorf("payload has a protocol 6 field: %s", payload)
	}
}

// The 8 KiB total of systemFiles: at the limit, and one byte above it on
// both the writer and the reader.
func TestSystemFilesTotalLimit(t *testing.T) {
	quarter := bytes.Repeat([]byte{0x41}, SystemFilesBytes/4)
	files := func(extra int) []SystemFile {
		var out []SystemFile
		for i := range 4 {
			data := quarter
			if i == 3 {
				data = bytes.Repeat([]byte{0x41}, SystemFilesBytes/4+extra)
			}
			out = append(out, SystemFile{Path: fmt.Sprintf("/etc/f%d", i), Mode: "0600", Data: data})
		}
		return out
	}
	if err := contextRun(files(0), nil).Validate(); err != nil {
		t.Fatalf("8 KiB: %v", err)
	}
	over := contextRun(files(1), nil)
	refusedMessage(t, over, "8 KiB and one byte")
	// The reader refuses it too: the payload is built by hand.
	payload, err := Marshal(contextRun(files(0), nil))
	if err != nil {
		t.Fatal(err)
	}
	last := base64.StdEncoding.EncodeToString(quarter)
	bigger := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0x41}, SystemFilesBytes/4+1))
	i := strings.LastIndex(string(payload), last)
	bad := string(payload[:i]) + bigger + string(payload[i+len(last):])
	var me *MessageError
	if _, err := DecodeHostControl([]byte(bad)); !errors.As(err, &me) {
		t.Errorf("decode of 8 KiB and one byte: %v", err)
	}
	// One file alone above the whole limit is refused before its base64 is
	// decoded.
	huge := runWith(func(r *ConfigureRun) {
		r.SystemFiles = []SystemFile{{Path: "/etc/x", Mode: "0600", Data: []byte("x")}}
	})
	payload, err = Marshal(huge)
	if err != nil {
		t.Fatal(err)
	}
	long := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0x41}, SystemFilesBytes+3))
	bad = strings.Replace(string(payload), `"data":"eA=="`, `"data":"`+long+`"`, 1)
	if _, err := DecodeHostControl([]byte(bad)); err == nil || !strings.Contains(err.Error(), "more than") {
		t.Errorf("one file over the limit: %v", err)
	}
}

func TestSystemFileRulesOnTheWriter(t *testing.T) {
	ok := SystemFile{Path: "/etc/x", Mode: "0644"}
	with := func(change func(*SystemFile)) ConfigureRun {
		f := ok
		change(&f)
		return contextRun([]SystemFile{f}, nil)
	}
	for what, m := range map[string]ConfigureRun{
		"outside /etc":   with(func(f *SystemFile) { f.Path = "/root/.ssh/authorized_keys" }),
		"/etc itself":    with(func(f *SystemFile) { f.Path = "/etc" }),
		"/etcx":          with(func(f *SystemFile) { f.Path = "/etcx/a" }),
		"dot dot":        with(func(f *SystemFile) { f.Path = "/etc/../root/x" }),
		"trailing slash": with(func(f *SystemFile) { f.Path = "/etc/x/" }),
		"257 bytes":      with(func(f *SystemFile) { f.Path = "/etc/" + strings.Repeat("a", 252) }),
		"mode 0755":      with(func(f *SystemFile) { f.Mode = "0755" }),
		"mode 4644":      with(func(f *SystemFile) { f.Mode = "4644" }),
		"twice":          contextRun([]SystemFile{ok, ok}, nil),
		"five": contextRun([]SystemFile{
			{Path: "/etc/a", Mode: "0644"}, {Path: "/etc/b", Mode: "0644"}, {Path: "/etc/c", Mode: "0644"},
			{Path: "/etc/d", Mode: "0644"}, {Path: "/etc/e", Mode: "0644"},
		}, nil),
	} {
		refusedMessage(t, m, what)
	}
}

func TestContextFileRulesOnTheWriter(t *testing.T) {
	with := func(change func(*ContextFile)) ConfigureRun {
		f := claudeMD()
		change(&f)
		return contextRun(nil, []ContextFile{f})
	}
	seventeen := []ContextFile{}
	for i := range 17 {
		seventeen = append(seventeen, ContextFile{ID: fmt.Sprintf("e%d", i), Base: ContextBaseHome, Path: "a"})
	}
	for what, m := range map[string]ConfigureRun{
		"id capital":    with(func(f *ContextFile) { f.ID = "A" }),
		"id 33 bytes":   with(func(f *ContextFile) { f.ID = strings.Repeat("a", 33) }),
		"id empty":      with(func(f *ContextFile) { f.ID = "" }),
		"base root":     with(func(f *ContextFile) { f.Base = "root" }),
		"path absolute": with(func(f *ContextFile) { f.Path = "/etc/shadow" }),
		"path dot dot":  with(func(f *ContextFile) { f.Path = "a/../../b" }),
		"path empty":    with(func(f *ContextFile) { f.Path = "" }),
		"path 513":      with(func(f *ContextFile) { f.Path = strings.Repeat("p", 513) }),
		"id twice":      contextRun(nil, []ContextFile{claudeMD(), claudeMD()}),
		"seventeen":     contextRun(nil, seventeen),
	} {
		refusedMessage(t, m, what)
	}
	if err := contextRun(nil, seventeen[:16]).Validate(); err != nil {
		t.Errorf("sixteen: %v", err)
	}
}

func TestContextRequestRulesOnTheWriter(t *testing.T) {
	for what, m := range map[string]Message{
		"list negative":   ContextList{Request: -1, Entry: "a"},
		"list over max":   ContextList{Request: MaxSafeInteger + 1, Entry: "a"},
		"list entry path": ContextList{Request: 1, Entry: "a/b"},
		"read index 64":   ContextRead{Request: 1, Entry: "a", Index: 64},
		"read index -1":   ContextRead{Request: 1, Entry: "a", Index: -1},
		"read entry ..":   ContextRead{Request: 1, Entry: "..", Index: 0},
	} {
		refusedMessage(t, m, what)
	}
}

// The guest's answers: what the host must refuse. The guest builds them, so
// Validate is its own check before it sends.
func TestContextAnswerRulesOnTheWriter(t *testing.T) {
	sixtyFive := []ContextListedFile{}
	for i := range 65 {
		sixtyFive = append(sixtyFive, ContextListedFile{Name: fmt.Sprintf("f%d", i)})
	}
	ok := ContextStatusOK
	for what, m := range map[string]Message{
		"listed status":       ContextListed{Status: "error", Files: []ContextListedFile{}},
		"listed failed files": ContextListed{Status: ContextStatusFailed, Files: []ContextListedFile{{Name: "a"}}},
		"listed 65":           ContextListed{Status: ok, Files: sixtyFive},
		"listed absolute":     ContextListed{Status: ok, Files: []ContextListedFile{{Name: "/a"}}},
		"listed dot dot":      ContextListed{Status: ok, Files: []ContextListedFile{{Name: "a/../b"}}},
		"listed negative":     ContextListed{Status: ok, Files: []ContextListedFile{{Name: "a", Size: -1}}},
		"listed twice":        ContextListed{Status: ok, Files: []ContextListedFile{{Name: "a"}, {Name: "a"}}},
		"data status":         ContextData{Status: "partial"},
		"data refused data":   ContextData{Status: ContextStatusRefused, Data: []byte("x")},
		"data refused size":   ContextData{Status: ContextStatusRefused, Size: 1},
		"data refused trunc":  ContextData{Status: ContextStatusRefused, Truncated: true},
		"data negative size":  ContextData{Status: ok, Size: -1},
		"data longer":         ContextData{Status: ok, Size: 1, Data: []byte("ab")},
		"data truncated no":   ContextData{Status: ok, Size: 3, Data: []byte("ab")},
		"data truncated yes":  ContextData{Status: ok, Size: 2, Data: []byte("ab"), Truncated: true},
		"data over 256 KiB": ContextData{Status: ok, Size: ContextDataBytes + 1,
			Data: make([]byte, ContextDataBytes+1)},
	} {
		refusedMessage(t, m, what)
	}
	if err := (ContextListed{Status: ok, Files: sixtyFive[:64]}).Validate(); err != nil {
		t.Errorf("sixty-four files: %v", err)
	}
}

// 256 KiB of data is the limit; one byte more is refused on decode, before the
// base64 is decoded.
func TestContextDataLimitOnTheReader(t *testing.T) {
	full := ContextData{
		Request: 1, Status: ContextStatusOK, Size: ContextDataBytes * 4,
		Data: bytes.Repeat([]byte{0x61}, ContextDataBytes), Truncated: true,
	}
	payload, err := Marshal(full)
	if err != nil {
		t.Fatal(err)
	}
	back, err := DecodeGuestControl(payload)
	if err != nil {
		t.Fatalf("256 KiB: %v", err)
	}
	if !reflect.DeepEqual(back, full) {
		t.Errorf("round trip differs")
	}
	if len(payload) > MaxPayload-MessageRoom {
		t.Errorf("a full contextData is %d bytes", len(payload))
	}
	old := base64.StdEncoding.EncodeToString(full.Data)
	for _, n := range []int{ContextDataBytes + 1, ContextDataBytes + 3} {
		more := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0x61}, n))
		bad := strings.Replace(string(payload), old, more, 1)
		var me *MessageError
		if _, err := DecodeGuestControl([]byte(bad)); !errors.As(err, &me) {
			t.Errorf("%d bytes: %v", n, err)
		}
	}
}

// The worst case of configureRun with the protocol 6 fields.
func TestTheWorstCaseConfigureRunWithContext(t *testing.T) {
	quote := `"`
	m := baseConfigureRun()
	m.MountPath = "/" + strings.Repeat("a", PathBytes-1)
	m.WorkingFolder = m.MountPath
	m.GuestUser.Home = "/" + strings.Repeat(quote, PathBytes-1)
	m.Environment = map[string]string{}
	for i := range EnvironmentEntries {
		m.Environment[strings.Repeat("A", 126)+fmt.Sprintf("%02d", i)] = strings.Repeat(quote, EnvironmentValueBytes)
	}
	m.Argv = nil
	for range ArgvEntries {
		m.Argv = append(m.Argv, strings.Repeat("\n", ArgumentBytes))
	}
	m.CACertificate = strings.Repeat("\x01", CACertificateBytes)
	m.VMLocalFolders = nil
	for i := range VMLocalFolders {
		m.VMLocalFolders = append(m.VMLocalFolders, fmt.Sprintf("%03d", i)+strings.Repeat(quote, 509))
	}
	m.HomeFiles = nil
	for i := range HomeFiles {
		m.HomeFiles = append(m.HomeFiles, HomeFile{
			Path: fmt.Sprintf("%02d", i) + strings.Repeat(quote, 510), Mode: "0600",
			Data: bytes.Repeat([]byte{0xFF}, HomeFilesBytes/HomeFiles),
		})
	}
	m.SystemFiles = nil
	for i := range SystemFiles {
		m.SystemFiles = append(m.SystemFiles, SystemFile{
			Path: fmt.Sprintf("/etc/%d", i) + strings.Repeat(quote, SystemFilePathBytes-6), Mode: "0600",
			Data: bytes.Repeat([]byte{0xFF}, SystemFilesBytes/SystemFiles),
		})
	}
	m.ContextFiles = nil
	for i := range ContextFiles {
		m.ContextFiles = append(m.ContextFiles, ContextFile{
			ID: fmt.Sprintf("%02d", i) + strings.Repeat("a", ContextIDBytes-2), Base: ContextBaseWorkspace,
			Path: fmt.Sprintf("%02d", i) + strings.Repeat(quote, RelativePathBytes-2), Folder: true,
		})
	}
	payload, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	// With SystemFilesBytes at 8 KiB the worst case leaves MessageRoom (R22-1)
	// free; at 16 KiB it was 990,799 bytes, 7,759 bytes over.
	if len(payload) > MaxPayload-MessageRoom {
		t.Errorf("worst case is %d bytes, more than %d", len(payload), MaxPayload-MessageRoom)
	}
	if _, err := MarshalFrame(m); err != nil {
		t.Errorf("worst case: %v", err)
	}
	// The protocol 6 fields alone at their limits, on a plain run, fit.
	small := baseConfigureRun()
	small.SystemFiles, small.ContextFiles = m.SystemFiles, m.ContextFiles
	payload, err = Marshal(small)
	if err != nil {
		t.Fatal(err)
	}
	if len(payload) > MaxPayload-MessageRoom {
		t.Errorf("the protocol 6 fields alone are %d bytes", len(payload))
	}
}
