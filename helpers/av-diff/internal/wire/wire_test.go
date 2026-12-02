package wire

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

const goodStart = `{"v":1,"exclude":[{"pattern":".env","reason":"an environment file","filesOnly":true},{"pattern":".env.example","keep":true}],"vmLocal":["node_modules"],"aviaryFiles":[".aviary"],"limits":{"maxFiles":10}}`

func TestDecodeStartGood(t *testing.T) {
	s, err := DecodeStart(strings.NewReader(goodStart))
	if err != nil {
		t.Fatal(err)
	}
	if len(s.Exclude) != 2 || !s.Exclude[1].Keep || s.Limits.MaxFiles != 10 {
		t.Fatalf("decoded %+v", s)
	}
	eff := s.Limits.Effective()
	if eff.MaxFiles != 10 || eff.MaxPathBytes != MaxPathBytes || eff.TreeSeconds != TreeSeconds {
		t.Fatalf("effective %+v", eff)
	}
}

func TestDecodeStartRefuses(t *testing.T) {
	cases := map[string]string{
		"empty":           ``,
		"null":            `null`,
		"array":           `[]`,
		"no version":      `{}`,
		"version 2":       `{"v":2}`,
		"unknown field":   `{"v":1,"run":true}`,
		"trailing data":   `{"v":1} {"v":1}`,
		"trailing junk":   `{"v":1}x`,
		"bad pattern":     `{"v":1,"exclude":[{"pattern":"["}]}`,
		"empty pattern":   `{"v":1,"exclude":[{"pattern":""}]}`,
		"NUL pattern":     `{"v":1,"exclude":[{"pattern":"a\u0000"}]}`,
		"vmLocal slash":   `{"v":1,"vmLocal":["a/b"]}`,
		"vmLocal dotdot":  `{"v":1,"vmLocal":[".."]}`,
		"aviary absolute": `{"v":1,"aviaryFiles":["/etc"]}`,
		"aviary dotdot":   `{"v":1,"aviaryFiles":["a/../b"]}`,
		"raise maxFiles":  `{"v":1,"limits":{"maxFiles":200001}}`,
		"negative limit":  `{"v":1,"limits":{"treeSeconds":-1}}`,
		"raise time":      `{"v":1,"limits":{"treeSeconds":121}}`,
		"tiny record":     `{"v":1,"limits":{"maxRecordBytes":10}}`,
		"invalid UTF-8":   "{\"v\":1,\"vmLocal\":[\"\xff\"]}",
		"wrong type":      `{"v":"1"}`,
	}
	for name, msg := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeStart(strings.NewReader(msg)); !errors.Is(err, ErrBadMessage) {
				t.Fatalf("got %v, want a bad message", err)
			}
		})
	}
}

func TestDecodeStartOversize(t *testing.T) {
	msg := `{"v":1,"vmLocal":["` + strings.Repeat("a", MaxStartBytes) + `"]}`
	if _, err := DecodeStart(strings.NewReader(msg)); !errors.Is(err, ErrBadMessage) {
		t.Fatalf("got %v", err)
	}
}

func TestDecodeFileRequest(t *testing.T) {
	q, err := DecodeFileRequest(strings.NewReader(`{"v":1,"path":"a/b\nc"}`))
	if err != nil || q.Path != "a/b\nc" {
		t.Fatalf("got %+v %v", q, err)
	}
	for _, msg := range []string{
		`{"v":1,"path":"../x"}`, `{"v":1,"path":"/etc/passwd"}`, `{"v":1,"path":"a//b"}`,
		`{"v":1,"path":""}`, `{"v":1,"path":"a/./b"}`, `{"v":1,"path":"a\u0000b"}`,
		`{"v":1,"path":"` + strings.Repeat("n", 256) + `"}`, `{"v":1}`, `{"v":1,"path":"a","x":1}`,
	} {
		if _, err := DecodeFileRequest(strings.NewReader(msg)); !errors.Is(err, ErrBadMessage) {
			t.Errorf("%q: got %v", msg, err)
		}
	}
}

func TestWriterRecordLimitAndAbort(t *testing.T) {
	var out bytes.Buffer
	w := NewWriter(&out, 2*MaxPathBytes+1024)
	if err := w.Write(Change{Type: TypeChange, Kind: KindAdded, Path: "a"}); err != nil {
		t.Fatal(err)
	}
	var le *LimitError
	if err := w.Write(Change{Type: TypeChange, Path: strings.Repeat("x", 20000)}); !errors.As(err, &le) {
		t.Fatalf("got %v, want a limit error", err)
	}
	if ok, err := w.Abort(Limit{Limit: LimitTime, Max: 1}); !ok || err != nil {
		t.Fatalf("abort %v %v", ok, err)
	}
	if ok, _ := w.Close(); ok {
		t.Fatal("close after abort must report false")
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("lines %q", lines)
	}
	var l Limit
	if err := json.Unmarshal([]byte(lines[1]), &l); err != nil || l.Type != TypeLimit {
		t.Fatalf("last line %q", lines[1])
	}
}
