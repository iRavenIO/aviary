package proto

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

var bulkFixtureDir = filepath.Join(fixtureDir, "bulk")

type bulkFixtureFrame struct {
	Type    string `json:"type"`
	Path    string `json:"path"`
	Mode    int64  `json:"mode"`
	Size    int64  `json:"size"`
	Hex     string `json:"hex"`
	Files   int64  `json:"files"`
	Bytes   int64  `json:"bytes"`
	Skipped int64  `json:"skipped"`
}

type bulkFixtureStream struct {
	Name    string             `json:"name"`
	File    string             `json:"file"`
	Persist []string           `json:"persist"`
	Expect  string             `json:"expect"`
	Reason  string             `json:"reason"`
	Frames  []bulkFixtureFrame `json:"frames"`
	Result  *BulkResult        `json:"result"`
}

type bulkFixtures struct {
	Limits  map[string]int64    `json:"limits"`
	Streams []bulkFixtureStream `json:"streams"`
	Control []struct {
		Name, File, Expect, Reason string
	} `json:"control"`
}

func loadBulkFixtures(tb testing.TB) bulkFixtures {
	tb.Helper()
	data, err := os.ReadFile(filepath.Join(bulkFixtureDir, "cases.json"))
	if err != nil {
		tb.Fatal(err)
	}
	var out bulkFixtures
	if err := json.Unmarshal(data, &out); err != nil {
		tb.Fatal(err)
	}
	return out
}

func (f bulkFixtureFrame) frame(tb testing.TB) BulkFrame {
	switch f.Type {
	case "file":
		return BulkFile{Path: f.Path, Mode: f.Mode, Size: f.Size}
	case "data":
		b, err := hex.DecodeString(f.Hex)
		if err != nil {
			tb.Fatal(err)
		}
		return BulkData{Bytes: b}
	case "end":
		return BulkEnd{Files: f.Files, Bytes: f.Bytes, Skipped: f.Skipped}
	case "abort":
		return BulkAbort{}
	}
	tb.Fatalf("unknown fixture frame %q", f.Type)
	return nil
}

// runBulkStream reads a whole stream as the guest does: frame, decode, take.
func runBulkStream(raw []byte, persist []string) ([]BulkFrame, *BulkReceiver, error) {
	r := NewBulkReader(bytes.NewReader(raw))
	recv := NewBulkReceiver(persist)
	var got []BulkFrame
	for {
		f, err := r.ReadFrame()
		if errors.Is(err, io.EOF) {
			return got, recv, recv.Finish()
		}
		if err != nil {
			return got, recv, err
		}
		m, err := DecodeBulkFrame(f)
		if err != nil {
			return got, recv, err
		}
		got = append(got, m)
		if err := recv.Take(m); err != nil {
			return got, recv, err
		}
		if recv.Done() || recv.Aborted() {
			// The guest stops reading here; a frame after it is an error
			// only when the caller reads on, so the fixture reads on.
			continue
		}
	}
}

func TestBulkFixtures(t *testing.T) {
	fx := loadBulkFixtures(t)
	if len(fx.Streams) != 54 || len(fx.Control) != 4 {
		t.Errorf("bulk/cases.json has %d streams and %d control cases, want 54 and 4",
			len(fx.Streams), len(fx.Control))
	}
	for _, c := range fx.Streams {
		t.Run(c.Name, func(t *testing.T) {
			raw := fixtureBulkHex(t, c.File)
			got, recv, err := runBulkStream(raw, c.Persist)
			switch c.Expect {
			case "refuse":
				if err == nil {
					t.Fatalf("accepted: %s", c.Reason)
				}
				return
			case "value", "abort":
			default:
				t.Fatalf("unknown expect %q", c.Expect)
			}
			want := make([]BulkFrame, 0, len(c.Frames))
			for _, f := range c.Frames {
				want = append(want, f.frame(t))
			}
			if !reflect.DeepEqual(got, want) {
				t.Errorf("frames %v, want %v", got, want)
			}
			var enc []byte
			for _, m := range want {
				f, err := EncodeBulkFrame(m)
				if err != nil {
					t.Fatal(err)
				}
				b, err := f.Encode()
				if err != nil {
					t.Fatal(err)
				}
				enc = append(enc, b...)
			}
			if !bytes.Equal(enc, raw) {
				t.Errorf("encoding differs from the fixture")
			}
			if c.Expect == "abort" {
				if err == nil || !recv.Aborted() {
					t.Errorf("abort: err %v, aborted %v", err, recv.Aborted())
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if recv.Result() != *c.Result {
				t.Errorf("result %+v, want %+v", recv.Result(), *c.Result)
			}
		})
	}
	for _, c := range fx.Control {
		t.Run("control-"+c.Name, func(t *testing.T) {
			payload, err := os.ReadFile(filepath.Join(bulkFixtureDir, c.File+".json"))
			if err != nil {
				t.Fatal(err)
			}
			m, err := DecodeHostControl(payload)
			if c.Expect != "value" {
				if !isMessageError(err) {
					t.Fatalf("accepted: %v", err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			out, err := Marshal(m)
			if err != nil || !bytes.Equal(out, payload) {
				t.Errorf("Marshal = %s, %v; want %s", out, err, payload)
			}
		})
	}
}

func fixtureBulkHex(tb testing.TB, file string) []byte {
	tb.Helper()
	text, err := os.ReadFile(filepath.Join(bulkFixtureDir, file+".hex"))
	if err != nil {
		tb.Fatal(err)
	}
	b, err := hex.DecodeString(strings.TrimSpace(string(text)))
	if err != nil {
		tb.Fatal(err)
	}
	return b
}

func TestBulkLimitsMatchTheSharedFixture(t *testing.T) {
	got := loadBulkFixtures(t).Limits
	want := map[string]int64{
		"payloadBytes": BulkPayloadBytes, "files": BulkFiles, "fileBytes": BulkFileBytes,
		"totalBytes": BulkTotalBytes, "pathBytes": BulkPathBytes, "modeMax": BulkModeMax,
		"skippedMax": BulkSkippedMax, "persistEntries": PersistEntries,
		"persistEntryBytes": PersistEntryBytes,
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("limits %v, want %v", got, want)
	}
}

func TestEveryBulkFixtureFileIsUsed(t *testing.T) {
	fx := loadBulkFixtures(t)
	entries, err := os.ReadDir(bulkFixtureDir)
	if err != nil {
		t.Fatal(err)
	}
	used := map[string]bool{"cases.json": true}
	for _, c := range fx.Streams {
		used[c.File+".hex"] = true
	}
	for _, c := range fx.Control {
		used[c.File+".json"] = true
	}
	for _, e := range entries {
		if !used[e.Name()] {
			t.Errorf("unused fixture file %s", e.Name())
		}
		delete(used, e.Name())
	}
	if len(used) != 0 {
		t.Errorf("missing fixture files %v", used)
	}
}

func TestBulkEncodeRefusesValuesOutOfRange(t *testing.T) {
	for _, m := range []BulkFrame{
		BulkFile{Path: "", Mode: 0o600},
		BulkFile{Path: "/a", Mode: 0o600},
		BulkFile{Path: "a/../b", Mode: 0o600},
		BulkFile{Path: "a\x00b", Mode: 0o600},
		BulkFile{Path: "a\xff", Mode: 0o600},
		BulkFile{Path: strings.Repeat("a", BulkPathBytes+1), Mode: 0o600},
		BulkFile{Path: "a", Mode: 0o1000},
		BulkFile{Path: "a", Mode: -1},
		BulkFile{Path: "a", Size: BulkFileBytes + 1},
		BulkFile{Path: "a", Size: -1},
		BulkData{},
		BulkData{Bytes: make([]byte, BulkPayloadBytes+1)},
		BulkEnd{Files: BulkFiles + 1},
		BulkEnd{Bytes: BulkTotalBytes + 1},
		BulkEnd{Skipped: BulkSkippedMax + 1},
		BulkEnd{Files: -1},
	} {
		if _, err := EncodeBulkFrame(m); !isMessageError(err) {
			t.Errorf("EncodeBulkFrame(%v) = %v", m, err)
		}
		if err := NewBulkReceiver([]string{"~/a"}).Take(m); err == nil {
			t.Errorf("the receiver took %v", m)
		}
	}
}

func TestBulkReceiverFileCountLimit(t *testing.T) {
	recv := NewBulkReceiver([]string{"~/.s"})
	for i := range BulkFiles {
		if err := recv.Take(BulkFile{Path: fmt.Sprintf(".s/%d", i), Mode: 0o600}); err != nil {
			t.Fatalf("file %d: %v", i, err)
		}
	}
	if err := recv.Take(BulkFile{Path: ".s/over", Mode: 0o600}); err == nil {
		t.Fatal("took one file over the limit")
	}
}

func TestBulkReceiverTotalLimit(t *testing.T) {
	chunk := BulkData{Bytes: make([]byte, BulkPayloadBytes)}
	fill := func(recv *BulkReceiver) {
		for i := range BulkTotalBytes / BulkFileBytes {
			if err := recv.Take(BulkFile{Path: fmt.Sprintf(".s/%d", i), Size: BulkFileBytes}); err != nil {
				t.Fatal(err)
			}
			for range BulkFileBytes / BulkPayloadBytes {
				if err := recv.Take(chunk); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	recv := NewBulkReceiver([]string{"~/.s"})
	fill(recv)
	if err := recv.Take(BulkFile{Path: ".s/over", Size: 1}); err == nil {
		t.Fatal("took a byte over the total")
	}
	recv = NewBulkReceiver([]string{"~/.s"})
	fill(recv)
	if err := recv.Take(BulkFile{Path: ".s/empty"}); err != nil {
		t.Fatalf("an empty file at the total: %v", err)
	}
	if err := recv.Take(BulkEnd{Files: 5, Bytes: BulkTotalBytes}); err != nil || !recv.Done() {
		t.Fatalf("end at the total: %v", err)
	}
}

func TestBulkReceiverErrorsAreSticky(t *testing.T) {
	recv := NewBulkReceiver([]string{"~/a"})
	if err := recv.Take(BulkData{Bytes: []byte("x")}); err == nil {
		t.Fatal("took data outside a record")
	}
	if err := recv.Take(BulkEnd{}); err == nil {
		t.Fatal("took an end frame after an error")
	}
	if err := recv.Finish(); err == nil {
		t.Fatal("finished after an error")
	}
}

func TestPersistHelpers(t *testing.T) {
	rel := PersistPaths([]string{"~/b", "bad", "~/a/c", "~/../x"})
	if !reflect.DeepEqual(rel, []string{"a/c", "b"}) {
		t.Fatalf("PersistPaths = %v", rel)
	}
	for path, want := range map[string]bool{
		"b": true, "b/x": true, "a/c": true, "a/c/d/e": true,
		"a": false, "a/cd": false, "bb": false, "": false,
	} {
		if got := BelowPersist(path, rel); got != want {
			t.Errorf("BelowPersist(%q) = %v", path, got)
		}
	}
	for _, p := range [][]string{
		{"~/a", "~/a"}, {"~/a", "~/a/b"}, {"~/a/b", "~/a"}, {"~/"}, {"a"}, {"~/a/./b"},
		{"~/a", "~/b", "~/c", "~/d", "~/e", "~/f", "~/g", "~/h", "~/i"},
	} {
		if err := ValidatePersist("test", p); !isMessageError(err) {
			t.Errorf("ValidatePersist(%q) = %v", p, err)
		}
	}
	if err := ValidatePersist("test", []string{"~/a", "~/ab", "~/.claude"}); err != nil {
		t.Errorf("ValidatePersist: %v", err)
	}
}
