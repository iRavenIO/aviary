package sift

import (
	"strings"
	"testing"
)

func TestAnEraseBesideAnErrorDoesNotRepeatIt(t *testing.T) {
	in := strings.Repeat("a", 20) + "\rerror: disk\x1b[K\n"
	out := Sift(Input{Command: "x", Stdout: in}, Cap)
	if n := strings.Count(out.Stdout, "error: disk"); n != 1 {
		t.Fatalf("the error is there %d times: %q", n, out.Stdout)
	}
	if !out.Lost {
		t.Fatal("the overwritten text is not counted")
	}
}

func TestAPathWithATimeIsNotSplit(t *testing.T) {
	lines := []string{"./logs/2026-12-22T10:10:00/app.txt:0:x", "./logs/2026-12-22T10:10:00/app.txt:1:y"}
	got := grouped(lines, []bool{true, true}, fileLine, ":")
	if strings.Join(got, "\n") != strings.Join(lines, "\n") {
		t.Fatalf("grouped: %q", got)
	}
	plain := []string{"a/b.go:3:x", "a/b.go:4:see http://h/p:80:"}
	if got := grouped(plain, []bool{true, true}, fileLine, ":"); len(got) != 3 {
		t.Fatalf("not grouped: %q", got)
	}
}
