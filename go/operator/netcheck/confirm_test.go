package netcheck

import (
	"net"
	"testing"
	"time"
)

func TestConfirm(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = l.Close() }()
	gone, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	_ = gone.Close()
	before := time.Now().Add(-time.Second)
	_, port, _ := net.SplitHostPort(l.Addr().String())
	got := Confirm(t.Context(), []Target{
		{"nobody", gone.Addr().String()}, {"somebody", l.Addr().String()}, {"a name", "localhost:" + port}, {"everywhere", "0.0.0.0:" + port}, {"no port", "127.0.0.1"},
	})
	if len(got) != 1 || got[0].Name != "somebody" || got[0].Address != l.Addr().String() || got[0].ConfirmedAt.Before(before) || got[0].ConfirmedAt.After(time.Now()) {
		t.Errorf("%+v", got)
	}
}
