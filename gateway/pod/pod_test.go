package pod

import (
	"bytes"
	"context"
	"io"
	"os"
	"testing"
)

func TestOpenNeedsUsersOfTheirOwn(t *testing.T) {
	base := t.TempDir()
	for _, u := range []Users{{}, {1, 2, 3, 0, 0}, {1, 2, 2, 3, 0}, {1, 2, 3, 1, 0}, {1, 2, 3, 4, 4}} {
		if c, err := Open(context.Background(), base, u); err == nil {
			c.Close()
			t.Errorf("%+v was taken", u)
		}
	}
	if left, _ := os.ReadDir(base); len(left) != 0 {
		t.Error("something was made for users that were refused")
	}
}

func TestRecordsTakeNoControlMessage(t *testing.T) {
	var b bytes.Buffer
	if err := Send(&b, DropCounters{}); err != nil {
		t.Fatal(err)
	}
	if err := Send(&b, Stop{}); err != nil {
		t.Fatal(err)
	}
	r := NewRecords(&b)
	if m, err := r.Next(); err != nil || m.Type() != (DropCounters{}).Type() {
		t.Fatalf("%v %v", m, err)
	}
	if _, err := r.Next(); err == nil || err == io.EOF {
		t.Errorf("a helper sent a control message: %v", err)
	}
}
