package hook

import (
	"strings"
	"testing"
	"time"
)

// aviary-request root and root-release (stage R): the command goes as a list,
// so argument borders are kept (review S2).
func TestRequestRootLines(t *testing.T) {
	for _, c := range []struct {
		args []string
		want string
	}{
		{[]string{"root", "/usr/bin/apt-get", "install", "-y", "jq"},
			`{"kind":"root","target":"root","argv":["/usr/bin/apt-get","install","-y","jq"]}` + "\n"},
		{[]string{"root", "--", "sh", "-c", "a b", "c"},
			`{"kind":"root","target":"root","argv":["sh","-c","a b","c"]}` + "\n"},
		{[]string{"root", "sh", "-c", "a", "b", "c"},
			`{"kind":"root","target":"root","argv":["sh","-c","a","b","c"]}` + "\n"},
		{[]string{"root", "--reason", "x"}, `{"kind":"root","target":"root","argv":["--reason","x"]}` + "\n"},
		{[]string{"root-release"}, `{"kind":"root-release","target":"root"}` + "\n"},
		{[]string{"root-release", "--", "/usr/bin/id"}, `{"kind":"root-release","target":"root","argv":["/usr/bin/id"]}` + "\n"},
	} {
		path, seen := fakeListener(t, "allowed\n")
		code, out, errOut := request(c.args, path, 5*time.Second)
		if code != AccessAllowed || out != "allowed\n" {
			t.Fatalf("%v: code %d out %q err %q", c.args, code, out, errOut)
		}
		if got := <-seen; got != c.want {
			t.Fatalf("%v: sent %q, want %q", c.args, got, c.want)
		}
	}
}

// Negative: root without a command is refused before anything is sent.
func TestRequestRootBadArguments(t *testing.T) {
	for _, args := range [][]string{{"root"}, {"root", "--"}} {
		code, _, errOut := request(args, "/nonexistent/a.sock", time.Second)
		if code != AccessUsage || !strings.Contains(errOut, "usage") {
			t.Fatalf("%v: code %d err %q", args, code, errOut)
		}
	}
}

// A long command full of characters JSON may escape still fits the line.
func TestRequestRootLongCommandFits(t *testing.T) {
	path, seen := fakeListener(t, "denied\n")
	code, _, errOut := request([]string{"root", "echo", strings.Repeat("<>&", 300)}, path, 5*time.Second)
	if code != AccessDenied {
		t.Fatalf("code %d err %q", code, errOut)
	}
	if got := <-seen; len(got) > 2048 {
		t.Fatalf("line of %d bytes", len(got))
	}
}
