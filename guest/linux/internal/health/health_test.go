package health

import (
	"bytes"
	"strings"
	"testing"
	"time"
)

func TestConsoleWritesOneLine(t *testing.T) {
	var b bytes.Buffer
	Console(&b).Report(Report{Kind: KindKernel, Detail: "Oops", Time: time.Now()})
	if got := b.String(); got != "aviary-health kernel: Oops\n" {
		t.Fatalf("got %q", got)
	}
}

func TestMultiCallsEveryReporterInOrder(t *testing.T) {
	var order []string
	a := ReporterFunc(func(Report) { order = append(order, "a") })
	b := ReporterFunc(func(Report) { order = append(order, "b") })
	Multi(a, b).Report(Report{})
	if strings.Join(order, "") != "ab" {
		t.Fatalf("order %v", order)
	}
}

func TestDefaultFilesAreAbsolute(t *testing.T) {
	for _, f := range DefaultFiles {
		if !strings.HasPrefix(f, "/") {
			t.Errorf("%s is not absolute", f)
		}
	}
}
