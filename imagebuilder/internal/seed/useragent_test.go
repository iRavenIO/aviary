package seed

import (
	"os"
	"strings"
	"testing"
)

// The agent browser's User-Agent (guest/linux/internal/browser/chromium.go)
// names the major version of the pinned Chromium. A raise of the pin must
// raise the User-Agent too.
func TestUserAgentFollowsChromiumPin(t *testing.T) {
	src, err := os.ReadFile("../../../guest/linux/internal/browser/chromium.go")
	if err != nil {
		t.Fatal(err)
	}
	major, _, _ := strings.Cut(ChromiumVersion, ".")
	if !strings.Contains(string(src), "Chrome/"+major+".0.0.0 ") {
		t.Fatalf("the agent browser's User-Agent does not name Chrome %s", major)
	}
}
