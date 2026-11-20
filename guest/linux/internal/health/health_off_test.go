//go:build !aviary_health

package health

import (
	"context"
	"testing"
)

// A product guest carries no loop: Start reports nothing and needs nothing.
func TestStartIsOffWithoutTheTag(t *testing.T) {
	if Enabled {
		t.Fatal("Enabled is true without the tag")
	}
	stop, err := Start(context.Background(), Config{Root: t.TempDir(), Reporter: ReporterFunc(func(Report) {
		t.Error("a report arrived")
	})})
	if err != nil {
		t.Fatal(err)
	}
	stop()
}
