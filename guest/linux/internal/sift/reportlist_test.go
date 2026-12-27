package sift

import (
	"io/fs"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// The rule ids a Sift report may name (proto/siftrules.json, which the daemon also checks)
// are the rules of the rules folder and the three fixed names.
func TestReportRulesEqualRulesFolder(t *testing.T) {
	names := []string{"cap", "generic", "repeat"}
	entries, err := fs.ReadDir(ruleFiles, "rules")
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		names = append(names, strings.TrimSuffix(e.Name(), ".json"))
	}
	slices.Sort(names)
	if !slices.Equal(names, proto.SiftRules) {
		t.Fatalf("proto/siftrules.json is %v, the rules folder gives %v", proto.SiftRules, names)
	}
}
