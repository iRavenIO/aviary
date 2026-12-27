package main

import (
	"os"
	"strings"
	"testing"
	"time"
)

func TestMeasureLeavesNothingBehind(t *testing.T) {
	folder := t.TempDir()
	var out strings.Builder
	if err := measure(t.Context(), folder, 20*time.Millisecond, []int{0, 1500}, &out); err != nil {
		t.Fatal(err)
	}
	if n := strings.Count(out.String(), "\n"); n != 6 {
		t.Errorf("%d lines:\n%s", n, out.String())
	}
	if left, err := os.ReadDir(folder); err != nil || len(left) > 0 {
		t.Errorf("left %v (%v)", left, err)
	}
}
