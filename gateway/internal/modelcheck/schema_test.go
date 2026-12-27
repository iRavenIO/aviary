package modelcheck

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/fstest"
)

func shippedMessages(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(rulesDir, "anthropic-messages"+SchemaFileSuffix))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func loadOne(name, content string) (*Set, error) {
	return Load(fstest.MapFS{name: &fstest.MapFile{Data: []byte(content)}})
}

// TestNewFieldByFileEdit: a field is added by editing the file alone.
func TestNewFieldByFileEdit(t *testing.T) {
	src := shippedMessages(t)
	body := []byte(msgBody(`,"new_option":{"a":1}`))
	before, err := loadOne("anthropic-messages.request.json", src)
	if err != nil {
		t.Fatal(err)
	}
	if r := before.Check("anthropic-messages", nil, cred, body); r.Reason != ReasonUnknownField {
		t.Fatalf("before edit: %+v", r)
	}
	edited := strings.Replace(src, `"fields": {`, `"fields": {
    "new_option": { "type": ["object"] },`, 1)
	after, err := loadOne("anthropic-messages.request.json", edited)
	if err != nil {
		t.Fatal(err)
	}
	if r := after.Check("anthropic-messages", nil, cred, body); !r.Allowed {
		t.Fatalf("after edit: %+v", r)
	}
}

func TestLoadRefusesBadFiles(t *testing.T) {
	src := shippedMessages(t)
	const name = "anthropic-messages.request.json"
	repl := func(old, new string) string {
		if !strings.Contains(src, old) {
			t.Fatalf("fixture text %q not in the shipped file", old)
		}
		return strings.Replace(src, old, new, 1)
	}
	cases := []struct {
		name, file, content string
	}{
		{"id differs from file name", "other.request.json", src},
		{"unknown top key", name, repl(`"id":`, `"extra": 1, "id":`)},
		{"top key wrong case", name, repl(`"checkedOn"`, `"checkedon"`)},
		{"duplicate key", name, repl(`"id": "anthropic-messages",`, `"id": "anthropic-messages", "id": "anthropic-messages",`)},
		{"missing checkedOn", name, repl(`"checkedOn": "2026-12-05",`, ``)},
		{"bad date", name, repl(`2026-12-05`, `2026-13-02`)},
		{"date form", name, repl(`2026-12-05`, `2 December 2026`)},
		{"bad method", name, repl(`"POST"`, `"post"`)},
		{"bad path", name, repl(`"/v1/messages"`, `"/v1/../messages"`)},
		{"unknown field key", name, repl(`"required": true, "check": "messages"`, `"required": true, "check": "messages", "optional": 1`)},
		{"unknown type", name, repl(`"type": ["number"]`, `"type": ["integer"]`)},
		{"unknown check", name, repl(`"check": "tools"`, `"check": "nothing"`)},
		{"check twice", name, repl(`"tools": { "type": ["array"], "check": "tools" }`, `"tools": { "type": ["array"], "check": "messages" }`)},
		{"items on non array", name, repl(`"stream": { "type": ["boolean"] }`, `"stream": { "type": ["boolean"], "items": "string" }`)},
		{"denied also allowed", name, repl(`"deniedFields": ["container", "mcp_servers"]`, `"deniedFields": ["container", "model"]`)},
		{"block allowed and denied", name, repl(`"container_upload"`, `"container_upload", "text"`)},
		{"system block denied", name, repl(`"systemBlocks": ["text"]`, `"systemBlocks": ["text", "server_tool_use"]`)},
		{"empty allowed blocks", name, repl(`"allowed": [`, `"allowed": [], "x": [`)},
		{"prefix without underscore", name, repl(`"memory_"`, `"memory"`)},
		{"prefix overlap", name, repl(`"memory_"`, `"web_"`)},
		{"name listed twice", name, repl(`"bash_", `, `"bash_", "bash_", `)},
		{"trailing data", name, src + "{}"},
		{"not JSON", name, "id: x"},
		{"too large", name, strings.Repeat(" ", MaxSchemaFileBytes+1)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := loadOne(tc.file, tc.content); err == nil {
				t.Fatal("loaded")
			}
		})
	}
}

func TestLoadFolder(t *testing.T) {
	if _, err := Load(fstest.MapFS{"README": &fstest.MapFile{Data: []byte("x")}}); err == nil {
		t.Fatal("empty folder loaded")
	}
	if _, err := LoadDir(filepath.Join(t.TempDir(), "missing")); err == nil {
		t.Fatal("missing folder loaded")
	}
	fsys := fstest.MapFS{
		"anthropic-messages.request.json": &fstest.MapFile{Data: []byte(shippedMessages(t))},
		"default-rules.json":              &fstest.MapFile{Data: []byte("not a schema")},
	}
	s, err := Load(fsys)
	if err != nil {
		t.Fatalf("other files in the folder must be left alone: %v", err)
	}
	if len(s.IDs()) != 1 {
		t.Fatalf("ids %v", s.IDs())
	}
}
