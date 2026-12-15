package hook

import (
	"strings"
	"testing"
	"time"
)

// A path request names a protected path relative to the project root
// (shared folder plan, section 4).
func TestRequestPathSendsTheRelativePath(t *testing.T) {
	path, seen := fakeListener(t, "allowed\n")
	code, out, _ := request([]string{"path", ".git/hooks", "--reason", "add a hook"}, path, 5*time.Second)
	if code != AccessAllowed || out != "allowed\n" {
		t.Fatalf("code %d, out %q", code, out)
	}
	if got := <-seen; got != `{"kind":"path","target":".git/hooks","reason":"add a hook"}`+"\n" {
		t.Fatalf("line %q", got)
	}
}

// Negative: a path that is absolute, climbs, is not clean or names a port is
// refused here and nothing is sent.
func TestRequestPathBadTargetsSendNothing(t *testing.T) {
	for _, args := range [][]string{
		{"path", "/etc/passwd"},
		{"path", "../x"},
		{"path", ".git/../x"},
		{"path", "."},
		{"path", ".git//hooks"},
		{"path", ".git/hooks/"},
		{"path", ".git/hooks", "--port", "22"},
	} {
		code, out, errOut := request(args, "/tmp/avh-none/none.sock", time.Second)
		if code != AccessUsage || out != "" || !strings.Contains(errOut, "usage:") {
			t.Errorf("%q: code %d, out %q", args, code, out)
		}
	}
}
