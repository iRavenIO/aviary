package sift

import "testing"

// An assignment of a name that picks the program, the config or the
// code a command runs is never wrapped.
func TestRewriteRefusesCodeNamesOfTheReview(t *testing.T) {
	for _, c := range []string{
		"GIT_EXEC_PATH=/tmp git pull", "GIT_CONFIG_GLOBAL=/tmp/c git pull",
		"NODE_PATH=/tmp tsc", "RIPGREP_CONFIG_PATH=/tmp/r rg TODO",
		"EDITOR=/tmp/e git commit -m x", "VISUAL=/tmp/v git commit -m x",
		"PAGER=/tmp/p git pull", "GIT_PAGER=cat git pull", "CC=/tmp/cc cargo build",
		"CXX=/tmp/cxx cargo build",
	} {
		if got, ok := Rewrite(c); ok {
			t.Errorf("%q was wrapped: %q", c, got)
		}
	}
	if _, ok := Rewrite("FOO=1 go test ./..."); !ok {
		t.Error("a plain assignment is no longer wrapped")
	}
}
