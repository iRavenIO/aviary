package policy

import (
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// The page for an administrator names every key that a policy can hold, and no other one.
func TestThePageNamesEveryKey(t *testing.T) {
	page, err := os.ReadFile("../../docs/policy.md")
	if err != nil {
		t.Fatal(err)
	}
	_, table, there := strings.Cut(string(page), "## 10. Every key a policy may name")
	if !there {
		t.Fatal("the page has no such table")
	}
	var said, is []string
	for _, row := range regexp.MustCompile("(?m)^\\| `([^`]+)`").FindAllStringSubmatch(table, -1) {
		said = append(said, row[1])
	}
	for _, k := range Keys() {
		if k.Class == ClassPolicy {
			is = append(is, k.Path)
		}
	}
	slices.Sort(said)
	slices.Sort(is)
	if !slices.Equal(said, is) {
		t.Errorf("the page has\n%v\nand not\n%v", said, is)
	}
}
